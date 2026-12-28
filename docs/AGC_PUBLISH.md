# 应用市场发布工具 agc-publish 使用说明

> `tools/agc-publish/` 是独立的 Node.js 命令行工具，覆盖应用市场（AGC）预览图的三步流程：在演示构建上自动采集 raw 截图、叠加设备框与文案生成三端预览图、调用 AGC Connect API 写入应用信息；另提供 `release-notes` 命令将新版本特性文案写入 AGC 当前草稿版本。
> 工具不参与应用打包，运行在开发者本机（要求 Node.js ≥ 18；截图采集还要求 hdc、DevEco Studio 自带的 hvigorw / Emulator 工具与模拟器），目前在 Linux 上开发验证。

## 1. 工作方式

完整流水线为 `capture`（可选，自动采集 raw 截图）→ `generate`（合成三端预览图）→ `upload`（写入 AGC 应用信息）。`generate` 一次运行完成指定语言（缺省为全部语言）三端全部预览图的生成：

1. 读取 `tools/agc-publish/config.json`（语言清单、特性文案、预览图序列、三端输出尺寸、设备框素材、屏幕区域坐标）；
2. 渲染前一次性校验配置结构与全部引用文件，任何缺失立即报错退出、不产出文件；
3. 用 Playwright 无头 Chromium 加载三端 HTML 模板，将 raw 截图（`.png` 或 `.jpg`，PNG 优先）以等比缩放居中裁剪（`object-fit: cover`）填入设备框屏幕区域，叠加标题/副标题文案；
4. 按端与语言导出到 `output/<端>/<语言>/<特性>.png`，尺寸精确等于配置的 `outputSize`。

预览图序列（`shots`）为三端共享的特性 id 有序列表，每条引用 `features` 中的一个特性；顺序即输出与上传顺序，渲染风格按 raw 截图是否存在自动推导：

- 存在 `raw/<端>/<语言>/<特性>.png`（无 `.png` 时存在 `.jpg` 亦可）：渲染为 `screenshot` 风格——设备框内嵌截图，叠加标题/副标题；
- `.png` 与 `.jpg` 均缺失：自动退化为 `feature` 特性图——不渲染设备框与截图，文案放大后居中占满画布，配线性图标、胶囊标签、柔光圆与点阵装饰。输出摘要中对退化产物标注「（无截图，特性图）」，便于发现文件名笔误导致的意外降级。

三端布局：手机端与平板端为竖排（上方文案、下方设备框），2in1 端为横排（左侧设备框、右侧文案）；`feature` 风格下三端均为文案居中。

冒烟与真实生成彻底隔离：`npm run smoke` 使用独立可丢弃工作区 `raw-smoke/`（gitignore），占位素材只写入该工作区且每次运行清空重建，真实 `raw/` 目录不被冒烟写入或覆盖任何文件；占位素材脚本的 `--raw-dir` 只允许解析后等于工具目录下 `raw-smoke` 的路径，拒绝 `raw/`、`assets/` 等越界目录、白名单外的绝对路径/祖先路径以及符号链接/普通文件替代；
真实 `npm run generate` 只读取真实 `raw/`，raw 截图稀疏提供（仅部分端/语言组合有真实图）时，缺真实图的组合自动退化为特性图，不使用任何占位图。

## 2. 安装

在 `tools/agc-publish/` 目录下执行：

```bash
npm install
npx playwright install chromium
```

首次运行前需完成 `npm install`；使用 `generate` / `capture` 时还需执行 `npx playwright install chromium`（Chromium 下载到 `~/.cache/ms-playwright/`）。

## 3. 目录结构

```text
tools/agc-publish/
├── package.json          # 依赖与 npm scripts
├── tsconfig.json
├── config.json           # 唯一内容来源：语言、特性文案、预览图序列、尺寸、素材、坐标
├── src/                  # 工具源码（TypeScript，经 tsx 直接运行；icons.ts 为特性图图标集）
├── templates/            # 三端 HTML 模板与共享样式
├── scripts/              # 占位素材生成、输出尺寸校验脚本
├── assets/frames/        # 设备框透明 PNG
│   ├── phone.png
│   ├── tablet.png
│   └── pc.png
├── assets/demo-share.pdf # 演示 PDF（平板/2in1 缺少预置 PDF 时推送到 Documents）
├── raw/                  # 截图输入（`.png` 与 `.jpg` 双格式，PNG 优先），按端与语言分子目录（gitignore）
│   ├── phone/<语言>/
│   ├── tablet/<语言>/
│   └── pc/<语言>/
├── raw-test/             # 可选采集调试目录（gitignore）：用于对比重截，不覆盖真实 raw/
├── raw-smoke/            # 冒烟工作区（gitignore，可丢弃）：每次冒烟清空重建，占位素材只写入此处
└── output/               # 生成产物，按端与语言分子目录（gitignore）
    ├── phone/<语言>/
    ├── tablet/<语言>/
    └── pc/<语言>/
```

`raw/`、`raw-test/`、`raw-smoke/`、`output/`、`node_modules/` 均在仓库 `.gitignore` 中，不入库。

## 4. raw 截图采集

raw 路径按约定推导：`raw/<端>/<语言>/<特性>.png` 或 `.jpg`（同一条目两种格式并存时优先使用 `.png`），文件名即 `shots` 中的特性 id；输出文件名与之一致，二者可追溯对应。

### 4.1 自动采集（capture）

自动采集依赖演示分支（`capture.branch`）的 git worktree：该分支在发送页注入虚拟设备，提供演示场景菜单、任务/接收历史种子。采集前在演示分支 worktree 中完成构建；如需同步主分支改动，先合并 `main`：

```bash
# 在演示分支 worktree 中
git merge main
hvigorw assembleHap --mode module
```

脚本不要求当前 checkout 所在分支：未传 `--demo-dir` 时通过 `git worktree list` 自动定位 `config.json` 的 `capture.branch` 对应的 worktree，找不到该 worktree 或目录分支不符时报错。
尚未创建演示 worktree 时可先 `git fetch` 再执行 `git worktree add ../HandySend-demo <演示分支>`（本地没有该分支时从对应远端分支创建）。模拟器名称在 `config.json` 的 `capture.devices` 中配置。

在 `tools/agc-publish/` 下：

```bash
# 采集手机端简体中文全部特性（模拟器需已启动）
npm run capture -- --platform phone --locale zh_Hans

# 三端 × 三语言一次采集（自动启动/停止本次拉起的模拟器）
npm run capture -- --start-emulators

# 只重截某几个特性或某端，写入 raw-test 供对比
npm run capture -- --platform tablet --locale en \
  --feature speed,background --raw-dir raw-test
```

参数：

| 参数 | 说明 |
|---|---|
| `--platform` | 端列表，逗号分隔；缺省三端 |
| `--locale` | 语言列表，逗号分隔；缺省 `config.json` 的全部语言 |
| `--feature` | 特性 id 列表；缺省全部 `shots`；只截指定特性时仍执行部署、切换系统语言等准备步骤 |
| `--raw-dir` | raw 根目录；缺省 `raw`，可用 `raw-test` 比较调试 |
| `--demo-dir` | 可选；演示分支 worktree 目录；缺省从 `git worktree list` 自动定位 `capture.branch` 对应目录 |
| `--build` | 采集前在演示 worktree 中执行 `hvigorw assembleHap --mode module` |
| `--start-emulators` | 模拟器未运行时自动 `--no-window` 启动本次使用的实例 |
| `--keep-emulators` | 本次启动的模拟器在结束后不停止 |

采集口径与坑：

- 每端按语言依次采集：切换系统语言后应用语言默认跟随系统，应用内若曾手动改过语言，脚本会在设置页改回「跟随系统」；系统未刷新前台或界面语言时由快速重启兜底；该端全部语言完成后系统语言切回简体中文。
- 各特性的场景操作与等待条件由 `src/capture.ts` 维护。每次部署后清理应用数据，任务历史从演示种子重新开始；`tasks` 截图前会先取消并删除上一语言 `speed` 留下的任务，避免速度任务混入任务列表。
- 2in1 端不采集 `background`，对应预览图由特性图兜底；2in1 端采集 `system` 后最小化文件管理器窗口，避免其出现在后续应用截图的桌面背景中。

采集阶段提示：

- 界面操作、部署与截图均直接通过 `hdc` 完成：`uitest` 负责布局快照、点击、滑动、输入、按键与截图，HAP 通过 `hdc file send` + `bm install` 安装并清理应用数据；
  模拟器启停与电量设置调用 DevEco Studio 自带的 `Emulator` 工具，`--build` 调用 `hvigorw assembleHap --mode module`；未设置 `DEVECO_HOME` / `DEVECO_CLI_STUDIO_PATH` 时从 PATH 中的 `hdc` 路径反推 DevEco Studio 目录。
- 模拟器没有蓝牙时发送页会显示「蓝牙未开启」警告横幅，脚本在每端首次采集时通过「设置 → 互传联盟 → 显示互传提醒」关闭；若互传总开关被关闭，`mta` 页会失败，需要先在设置中开启。
- 平板 / 2in1 模拟器默认没有预置演示 PDF，脚本首次采集前会把 `assets/demo-share.pdf` 推送到 Documents。
- `background` 依赖通知权限：清理应用数据后首次启动会弹出应用内权限引导半屏，脚本点击「开启所需权限」并依次允许通知、蓝牙系统权限弹窗后进入发送页；实况通知需应用退后台（按 Home）后才会出现在通知中心。
  模拟器有多个网卡时网页面板会提示「检测到多个网络接口」，属于模拟器网络环境的真实提示。
- 系统剪贴板无法通过 `hdc` 注入，`web` 的暂存文本通过文本弹窗直接输入（`uitest uiInput text` 加速），不做跨语言复用以免影响其他场景画面。
  首次拉起输入法会弹出系统输入法隐私同意与键盘布局引导页，脚本会自动点击「同意」「下一步」完成引导。
- 脚本不读取系统时钟，状态栏时间随采集时刻变化；电量通过模拟器命令统一设置。
- 采集不覆盖旧文件：同一路径成功截图后才替换；失败会保留旧图并以非零退出码结束。
- 需要排查慢步骤时加 `CAPTURE_TIMING=1` 运行，会逐阶段打印耗时（默认关闭）。

### 4.2 手动采集（回退）

- 截图也可由开发者自行截取（DevEco Studio 或系统截屏）后放入 `raw/`，路径约定与自动采集一致。
- 每种语言（简体中文 / 繁体中文 / 英文）需在对应应用语言下各截一套；缺少某语言某特性的截图时，对应预览图自动退化为特性图（不报错），可用 `--locale` 只生成指定语言。
- 截图宽高比与设备框屏幕区域不一致时，工具自动等比缩放居中裁剪填充，不会拉伸变形。
- 状态栏时间若需固定，需先在系统设置关闭「自动设置时间」再调整；不处理时各批次时间不一致。
- 模拟器无蓝牙导致发送页显示互传警告时，可在应用「设置 → 互传联盟（MTA）→ 显示互传提醒」中关闭后再截。

## 5. config.json 字段说明

```json
{
  "locales": ["zh_Hans", "zh_Hant", "en"],
  "localeConfigs": {
    "zh_Hans": { "fontFamily": "'HarmonyOS Sans SC', 'Noto Sans CJK SC', sans-serif" }
  },
  "features": {
    "mta": {
      "icon": "mta",
      "text": {
        "zh_Hans": { "tag": "互传联盟 MTA", "title": "支持互传联盟", "subtitle": "……" }
      }
    }
  },
  "shots": ["compat", "mta"],
  "platforms": {
    "phone": {
      "outputSize": { "width": 1080, "height": 1920 },
      "frame": {
        "image": "assets/frames/phone.png",
        "screenArea": { "x": 0.04, "y": 0.02, "width": 0.92, "height": 0.96 },
        "radius": 0.111
      }
    }
  }
}
```

上传与自动采集另有两段配置（与上例同属 `config.json`）：

```json
{
  "upload": {
    "packageName": "com.springtwr.handysend",
    "serviceAccountFile": "~/.config/handysend/agc-service-account.json",
    "languages": [
      { "lang": "zh-CN", "source": "zh_Hans" },
      { "lang": "en-GB", "source": "en" },
      { "lang": "en-US", "source": "en" },
      { "lang": "zh-HK", "source": "zh_Hant" },
      { "lang": "zh-TW", "source": "zh_Hant" }
    ],
    "platforms": {
      "phone": { "deviceType": 4, "showType": 0 },
      "tablet": { "deviceType": 5, "showType": 1 },
      "pc": { "deviceType": 19, "showType": 1, "excludeShots": ["background"] }
    }
  },
  "capture": {
    "branch": "demo/virtual-devices",
    "devices": { "phone": "Mate 80 Pro", "tablet": "MatePad Pro 13", "pc": "MateBook Pro" },
    "systemLanguages": { "zh_Hans": "简体中文", "zh_Hant": "繁體中文", "en": "English" }
  }
}
```

| 字段 | 类型 | 说明 |
|---|---|---|
| `locales` | array | 语言代码列表（如 `zh_Hans`），至少一个；语言代码仅允许字母、数字、下划线、连字符 |
| `localeConfigs` | object | 各语言的可选配置；`fontFamily` 为 CSS `font-family` 值，覆盖模板默认字体栈 |
| `features.<特性id>` | object | 特性条目；特性 id 仅允许字母、数字、下划线、连字符 |
| `features.<id>.icon` | string，可选 | 特性图线性图标名，须为 `src/icons.ts` 中定义的图标（link、mta、qr、share、bolt、tasks、background） |
| `features.<id>.text.<语言>` | object | 该语言的文案，必须覆盖 `locales` 全部语言，不允许多余语言键 |
| `text.<语言>.title` | string | 标题文案，必填；主标题以鸿蒙黑体 Bold 渲染 |
| `text.<语言>.subtitle` | string，可选 | 副标题文案；以鸿蒙黑体 Regular 渲染，空串视为未提供 |
| `text.<语言>.tag` | string，可选 | 特性图胶囊标签，仅特性图风格渲染，空串视为未提供 |
| `shots` | array | 三端共享的预览图序列，元素为特性 id 字符串，至少 1 条；条目数即每端每语言的输出张数；同一特性只能出现一次（否则输出文件名冲突）；渲染风格按 raw 截图存在与否自动推导 |
| `platforms` | object | 三端配置，`phone` / `tablet` / `pc` 三端必须齐备 |
| `platforms.<端>.outputSize` | object | 输出画布像素尺寸，`width` / `height` 均为正整数 |
| `platforms.<端>.frame.image` | string | 设备框 PNG 路径，相对工具目录；应为透明背景素材 |
| `platforms.<端>.frame.screenArea` | object | 框内屏幕区域，归一化坐标（见下） |
| `platforms.<端>.frame.radius` | number，可选 | 屏幕开孔圆角半径，归一化到框图宽度（见下）；缺省 0 表示直角开孔 |
| `upload.packageName` | string | 应用包名，上传时按包名自动查询 AGC appId |
| `upload.serviceAccountFile` | string，可选 | 缺省服务账号凭证路径（支持 `~`）；文件存在时无需设置环境变量 |
| `upload.languages` | array | AGC 语言列表，每项 `{ lang, source }`：`lang` 为 AGC 语言代码（不可重复），`source` 为来源本地语言（须在 `locales` 中）；可共用一套图；顺序即 `screenShotList` 顺序 |
| `upload.platforms.<端>.deviceType` | integer | AGC 设备类型：4 手机、5 平板、19 PC/2in1 |
| `upload.platforms.<端>.showType` | integer | 截图展现方向：0 竖屏、1 横屏 |
| `upload.platforms.<端>.excludeShots` | array，可选 | 该端不上传的预览图 id（须在 `shots` 中），如 2in1 排除 `background` |
| `capture.branch` | string | 演示分支名称；自动采集据此从 `git worktree list` 定位 worktree，也可用 `--demo-dir` 指定目录 |
| `capture.devices.<端>` | string | 该端自动采集使用的本地模拟器名称 |
| `capture.systemLanguages.<语言>` | string | 系统设置中该语言的原生名称，用于切换模拟器系统语言 |

### screenArea 归一化坐标

`screenArea` 描述设备框 PNG 中"屏幕"（截图应填入的区域）的位置与尺寸，四个值均为 **0–1 的比例值，相对框图像自身的宽高**，与框图分辨率无关：

- `x`、`y`：屏幕区域左上角到框图左上角的距离，分别除以框图宽、高；
- `width`、`height`：屏幕区域的宽、高，分别除以框图宽、高。

**获取方法**：用任意图像工具（GIMP、PNG 查看器等）打开设备框 PNG，量出屏幕区域的像素位置与尺寸，再除以框图总宽高。例如框图 1000×2000，屏幕区域距左 40px、距上 40px、宽 920px、高 1920px，则：

```text
x = 40/1000 = 0.04    y = 40/2000 = 0.02
width = 920/1000 = 0.92    height = 1920/2000 = 0.96
```

约束：`x + width` 与 `y + height` 不得超过 1（屏幕区域不得越出框图）。

### radius 开孔圆角

`radius` 描述设备框屏幕开孔的圆角半径，为 **0–1 的比例值，相对框图宽度**。渲染时截图区域会按此半径裁剪四角，避免直角截图从圆角开孔中露出。获取方法：量出开孔圆角半径的像素值后除以框图宽度，例如框图宽 1383px、圆角半径约 155px，则 `radius = 155/1383 ≈ 0.111`。开孔为直角时省略该字段即可。

更换设备框素材时，替换 `assets/frames/` 下的 PNG 并按新框重新标注 `screenArea`（必要时同步更新 `radius`）即可，无需改动任何代码。

## 6. 运行命令

在 `tools/agc-publish/` 目录下执行：

```bash
# 自动采集（详见 §4；自动定位演示分支 worktree，也可加 --demo-dir）
npm run capture -- --platform phone --locale zh_Hans

# 生成全部语言的全部预览图（读取 config.json 与 raw/ 截图）
npm run generate

# 只生成一种语言
npm run generate -- --locale zh_Hans

# 一键冒烟：生成占位素材 → 全语言生成 → 校验输出 PNG 尺寸
npm run smoke

# 校验并查看上传计划（不发起网络请求）
npm run upload -- --dry-run

# 上传全部预览图并写入 AGC 应用信息（详见 §7）
npm run upload

# 校验并查看新版本特性写入计划（不发起网络请求）
npm run release-notes -- /path/to/release-notes.json --dry-run

# 写入新版本特性到 AGC 当前草稿版本并回读校验（详见 §7.4）
npm run release-notes -- /path/to/release-notes.json
```

- `generate` 成功时打印每语言每端张数与产物路径，缺 raw 的条目标注「（无截图，特性图）」；重复运行直接覆盖同名产物。
- `--locale` 的值须为 `config.json` 的 `locales` 中声明的语言，否则报错并列出可用语言。
- `check-size`（`node scripts/check-size.mjs`）单独运行时按语言 × 端 × 条目校验既有产物尺寸与 `outputSize` 一致，不依赖图像库。
- `smoke` 会先执行占位素材脚本 `scripts/make-placeholder.mjs`，该脚本使用独立可丢弃工作区 `raw-smoke/`（gitignore）：每次运行清空重建，占位素材（`shots` 前两条特性：首条生成 `.png`、第二条生成 `.jpg`，覆盖 png/jpg/无图三条识别路径）只写入工作区，真实 `raw/` 目录不被写入或覆盖任何文件；该脚本的 `--raw-dir` 只允许解析后等于工具目录下的 `raw-smoke`，越界路径及符号链接/普通文件替代直接报错退出；
  `smoke` 的生成与尺寸校验均以工作区为输入。真实 `generate`（`npm run generate`）只读取真实 `raw/`，raw 截图稀疏提供时缺真实图的组合自动退化为特性图。设备框占位仅在 `assets/frames/` 目标缺失时生成，已存在的设备框保持原样。

## 7. 写入 AGC 应用信息

`npm run upload` 读取 `output/<端>/<语言>/<特性>.png`，通过 AGC Connect API 上传文件并写入应用信息。上传前先 `npm run generate` 生成全部语言与端的产物；脚本不提供局部上传，避免 `screenShotList` 更新时漏掉其他语言或端。

`upload.languages` 把 AGC 语言映射到本地产物语言，多个 AGC 语言可共用一套图，但各自独立上传并持有各自的 `objectId`；每语言内 `objectIdList` 按 `shots` 顺序去除该端 `excludeShots`。

### 7.1 认证

凭证只放本机，不要提交到仓库或聊天。缺省读取 `config.json` 的 `upload.serviceAccountFile`（默认 `~/.config/handysend/agc-service-account.json`），文件存在时无需设置环境变量；显式环境变量优先于缺省文件。

| 环境变量 | 说明 |
|---|---|
| `AGC_SERVICE_ACCOUNT_FILE` | 可选；覆盖服务账号凭证 JSON 路径（支持 `~`），需包含 `key_id`、`private_key`、`sub_account` |
| `AGC_API_CLIENT_ID` + `AGC_API_CLIENT_SECRET` | 可选；API 客户端凭证，显式设置时优先于缺省服务账号文件 |
| `AGC_APP_ID` | 可选；直接指定应用 ID，缺省按 `upload.packageName` 查询 |
| `AGC_API_DOMAIN` | 可选；覆盖接口域名，缺省中国站 `https://connect-api.cloud.huawei.com` |

服务账号创建位置：HarmonyOS 开发者中心 → 开发者管理 → ID、证书和 Profile → 凭证 → 开发者级凭证 → 服务账号凭证；角色需为账号持有者、管理员、APP 管理员或运营。下载的 `*private.json` 放到缺省路径 `~/.config/handysend/agc-service-account.json`（权限 600）后直接运行：

```bash
npm run upload -- --dry-run
npm run upload
```

`--dry-run` 只校验本地文件、打印计划，不读取凭证也不请求接口；凭证与权限要等真实上传的认证与查询阶段才会验证。凭证放在其他位置时用 `AGC_SERVICE_ACCOUNT_FILE=/path/to/other.json npm run upload` 覆盖。

### 7.2 上传流程与校验

上传分三步：按 `upload.packageName`（或 `AGC_APP_ID`）查询 AGC 应用 ID；逐张请求 OBS 上传地址并上传 PNG 取得 `objectId`；把各语言的 `screenShotList` 写入应用信息。接口细节由 `src/upload.ts` 维护，字段映射来自 `config.json` 的 `upload` 配置。

上传前本地一次性校验：预览图张数在 AGC 要求的 3–10 张内、文件为有效 PNG、尺寸等于对应端 `outputSize`、单张不超过 5MB。任一失败即停止，不会发起网络请求。

### 7.3 审核与验证

- 脚本只写入应用信息，不自动提交审核。已上架应用更新应用介绍截图需在开发者中心走「升级同版本」并提交审核，审核通过后前台详情页才更新。
- 接口返回 HTTP 403 且响应为空时，多为凭证权限不足：确认凭证是 HarmonyOS 开发者中心的开发者级凭证，服务账号角色含账号持有者、管理员、APP 管理员或运营之一，且应用包名属于该账号；也可改用 API 客户端凭证验证。
- 首次在真实账号上使用前，先用 `--dry-run` 校验本地文件，再在开发者中心核对语言、设备类型与截图方向；`screenShotList` 的更新范围（按语言/设备覆盖还是全量覆盖）以账号实际返回为准，脚本按 `upload.languages` 与各端 `excludeShots` 全量写入。
- 华为《应用文件要求》中 PC/2in1 的分辨率与《素材规范》存在差异；本工具按配置的 `outputSize` 生成，实际上传以开发者中心校验结果为准。

### 7.4 写入新版本特性

`npm run release-notes -- <文案 JSON 路径>` 把新版本特性文案写入 AGC 应用当前草稿版本的语言描述信息，并逐语言回读校验；不自动提交审核。认证方式与环境变量同 §7.1。

文案 JSON 为对象，键为本地语言代码（对应 `upload.languages[].source`，当前为 `zh_Hans` / `zh_Hant` / `en`），值为该语言的纯文本新版本特性文案，不能为空。
`upload.languages` 中同一本地语言对应的多个 AGC 语言写入相同文案（当前简体中文写 `zh-CN`，繁体中文写 `zh-HK` 与 `zh-TW`，英文写 `en-GB` 与 `en-US`）；每种语言的完整文案不超过 1000 字符（AGC `newFeatures` 上限）。
`--dry-run` 只校验文案结构与长度并打印写入计划，不读取凭证也不请求接口。

写入流程分四步：按 `upload.packageName` 查询应用 ID；查询应用现有语言，目标语言缺失时在写入前报错；逐语言调用 `PUT /api/publish/v3/app-language-info` 平铺写入 `lang` 与 `newFeatures`；逐语言调用 `GET /api/publish/v3/app-info?lang=...` 回读 `languages[].newFeatures`，与写入内容逐字一致才算成功（最多尝试 3 次仍不一致即报错，已写入的语言不回滚）。

坑与口径：

- 写新版本特性必须走 `app-language-info` 的扁平 body；`PUT /api/publish/v3/app-info` 写 `newFeatures` 会返回成功但服务端不落库。
- 回读用 `GET /api/publish/v3/app-info?lang=<语言>`；`app-language-info` 没有 GET 接口（返回 404，不能用于区分平台或验证写入）。
- 接口返回 `code=0` 不代表成功，以回读 `newFeatures` 逐字一致为准；回读响应缺少 `newFeatures` 字段时按不一致处理。
- 已上架应用写入语言信息会更新当前草稿版本，不改变线上展示；需在开发者中心提交审核通过后才生效。

## 8. 常见调整

| 需求 | 操作 |
|---|---|
| AGC 尺寸规格变化 | 修改对应端 `outputSize`，仅此一处；画布与模板布局自适应 |
| 版本更新换截图 | 替换 `raw/<端>/<语言>/` 下的截图（`.png` 或 `.jpg`，文件名不变则配置不动） |
| 修改文案 | 修改对应特性在 `features.<id>.text.<语言>` 中的 `title` / `subtitle` / `tag` |
| 新增语言 | `locales` 与特性文案增加语言，补 `capture.systemLanguages` 与 `src/capture.ts` 的 `LOCALE_TEXTS`，再采集；上传时在 `upload.languages` 添加 `{ lang, source }` |
| 更换设备框 | 替换 `assets/frames/` 下的 PNG 并更新该端 `screenArea`。pc 端文案区压在框图右侧空白上，新框图右侧须保留约一成宽度的透明留白，否则需调整 `pc.html` 中文案区定位 |
| 增删预览图 | 增删顶层 `shots` 中的特性 id（引用已有或新增特性）；删去某条的 raw 截图即令该条退化为特性图 |
| 新增特性图图标 | 在 `src/icons.ts` 中添加 SVG 字符串，特性条目通过 `icon` 字段引用 |
| 调整布局/配色 | 修改 `templates/` 下对应端模板或 `templates/shared.css` |
| 更换采集模拟器 | 修改 `capture.devices` 中对应端的模拟器名称 |
| 系统语言名称变化 | 修改 `capture.systemLanguages` 中对应语言的原生名称 |
| AGC 语言/设备类型变化 | 修改 `upload.languages` 或 `upload.platforms`（含 `deviceType`、`showType`、`excludeShots`） |
| 调整采集场景或等待条件 | 修改 `src/capture.ts` 中对应场景函数 |
| 写入新版本特性 | 准备含 `zh_Hans` / `zh_Hant` / `en` 的文案 JSON，运行 `npm run release-notes -- <文件>` |

内容、文案、布局与尺寸调整不需要改 `src/`；采集场景、上传协议与新版本特性写入分别由 `src/capture.ts`、`src/upload.ts`、`src/release-notes.ts` 承担，AGC 认证与请求封装由 `src/agc.ts` 共用。

## 9. 字体依赖

文案渲染字体由 `localeConfigs.<语言>.fontFamily` 指定，按语言使用鸿蒙黑体（HarmonyOS Sans）：

- 简体中文：`HarmonyOS Sans SC`（主标题 Bold 字重、副标题 Regular 字重）
- 繁体中文：`HarmonyOS Sans TC`
- 英文：`HarmonyOS Sans`

开发机需安装对应字体（本机 Linux 位于 `/usr/share/fonts/harmonyos-sans/`，Windows / macOS 按各自方式安装后由系统字体名解析），缺字重时会按字体栈逐级回退（`Noto Sans CJK SC/TC`、`sans-serif`）。工具不打包字体文件。

## 10. 错误处理

渲染前一次性完成全部校验，任何一项失败即打印错误并以非零退出码结束，不产出任何结果文件：

| 场景 | 报错内容 |
|---|---|
| 设备框素材缺失 | 缺失文件的绝对路径与 `platforms.<端>.frame.image` |
| 模板/样式缺失 | 缺失文件的绝对路径 |
| 配置字段缺失或类型错误 | JSON 路径（如 `features.mta.text.zh_Hans.title`）与具体原因 |
| 特性文案缺语言 | JSON 路径与「字段缺失」 |
| 特性引用不存在 / 重复 | `shots` 中具体条目与原因 |
| 图标名未知 | 特性位置、错误图标名与全部可用图标名 |
| `--locale` 参数错误 | 参数格式错误或未知语言（列出可用语言） |
| 配置解析失败 | 解析错误的行列位置 |
| 渲染布局偏差 | 画布尺寸或屏幕区域实际值与期望值（容差 1px） |

采集与上传阶段同样在动作前校验前置条件，失败时直接报错并以非零退出码结束；错误信息包含可定位对象（模拟器、worktree、演示构建、系统语言参数、页面选择器、凭证或文件路径、AGC 张数限制与接口返回码），HTTP 403 时附凭证角色权限提示。
新版本特性写入会在发请求前校验文案 JSON 结构、语言覆盖与长度上限，任一失败即报错退出；回读校验失败同样以非零退出码结束。

raw 截图缺失（`.png` 与 `.jpg` 均不存在）不报错：对应预览图自动退化为特性图，输出摘要标注「（无截图，特性图）」。

渲染阶段内置布局自检：每张图导出前比对画布尺寸与屏幕区域换算位置，偏差超过 1px 即报错，避免尺寸或坐标错位的产物静默输出。
