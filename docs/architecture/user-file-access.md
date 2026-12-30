# 用户文件访问（选择、授权与句柄）

> 隶属架构文档；项目全貌见 [ARCHITECTURE.md](../ARCHITECTURE.md)。本主题覆盖发送侧的
> 文件选择上限、Picker URI 授权持久化、暂存区（staging）句柄复用，以及任务详情页的文件清单与缩略图策略。

## 1. 选择入口与数量上限

| 入口 | 选择器 | 单次上限 | 备注 |
|---|---|---|---|
| 文件 | `DocumentViewPicker` | `MAX_PICK_SELECT_NUMBER` | 文档选择器自身上限 500，应用选择上限以常量为准 |
| 图库（图片和视频） | `PhotoViewPicker` | `MAX_PICK_SELECT_NUMBER` | 不设 `MIMEType`，默认混选图片与视频 |
| 粘贴 | 系统安全控件 `PasteButton` | — | 不经过 Picker，读剪贴板纯文本 |
| 文本 | 应用内输入弹窗 | — | 不经过 Picker，正文写入沙箱文本文件 |

发送页仅提供上述四个入口，音频、文档、压缩包等统一从「文件」入口选择。`DocumentSelectOptions.defaultFilePathUri` 为空时选择器落在文件管理器的「最近访问」页，该页只列最近 30 天内访问过的文件（系统 UI 策略，应用侧无法改为默认展示全部），更早的文件需用户切到「浏览」页按目录查找。
鸿蒙 7 的文件选择器在「浏览」页提供分类聚合，更早版本没有。

图库入口合并图片与视频后，暂存项按扩展名区分两者（`isImageExtension`）：图片直接显示缩略图，视频由 `loadVideoPreview` 懒生成缩略图（多个视频按请求顺序串行解码），其余类型回退类型图标。

上限常量为 `model/TransferLimits.ets` 的 `MAX_PICK_SELECT_NUMBER`，两个 Picker 入口共用。

`StagedFile` 记录文件名、MIME、图片标记、源修改时间与真实大小；大小与修改时间在选择返回后由 `prefetchStagedMeta` 异步补全（受限并发、不阻塞 UI），补全完成前列表显示占位 `—`。手输文本条目另记正文预览 `textPreview`（换行折叠为空格），列表以正文代替沙箱文件名展示。

## 2. Picker URI 的授权

Picker 返回的 URI（`file://media/...`、`file://docs/...`）只带临时授权，**超过有效期后失效**（与进程是否重启无关；文件数量少时测试时间短，容易误判为授权一直有效）。

处理方式（`utils/UriPermission.ets`）：

- **选择后立即持久化**：`persistPickedUris` 调 `fileShare.persistPermission`（只读），把临时授权写入系统数据库（不占应用存储、不复制文件）；
- **访问前激活**：`ensureUriAccess` 调 `fileShare.activatePermission`，按下述时机调用：缩略图解码前（`FileEntryThumb`，仅可解码的图片）、打开类动作探测前（`FileLocationUtil`）；进程内用集合缓存成功/失败结果，避免重复 IPC；
- **删除时撤销**：清空或删除任务历史时 `revokeUriAccess` 撤销这些 URI 的持久化授权。

所需权限 `ohos.permission.FILE_ACCESS_PERSIST`（`system_grant`、normal 级）在 `module.json5` 声明；能力是否存在用 `canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')` 判定，不支持时静默降级。

**接收文件不走 Picker URI 授权**：接收目录中的文件是普通绝对路径，缩略图与打开动作按路径读取；
`normalizeFileLocation` 对普通路径返回 `needsPermissionActivation = false`，不调用按文件 URI 的 `activatePermission`。
只有落点本身是 `file://`（Picker 文档 URI、图库 URI）时才需要激活持久化授权。

未持久化过的历史条目（旧版本产生）无法激活，读取时按不可用降级并提示「文件暂不可用」。

### 2.1 接收目录的选择与授权

接收侧普通文件的保存目录由 `service/repository/ReceiveDirectory.ets` 唯一提供，LocalSend、网页上传与 MTA 三条接收链路共用，禁止各自解析路径。

- **默认目录**：`DocumentViewPicker.save` 的 DOWNLOAD 模式取 `Download/<包名>/`，返回的 URI 自带持久化授权；Picker 不可用时回退直接构造同一路径的文档类 URI。
- **自定义目录**：设置页「文件保存目录」经 `DocumentViewPicker.select` 的 `FOLDER` 模式选择，随后调用 `persistWritableUri` 持久化 `READ_MODE | WRITE_MODE` 授权；接收前经 `ensureWritableUriAccess` 激活。URI 存入设置项 `receiveDirectoryUri`，空串表示默认目录。
- **设备限制**：`FOLDER` 选择在手机/平板需 API 26+、2in1 需 API 13+，设置项与发送页共用 `isFolderSelectionSupported()`（系统能力 `FolderSelection` + 设备类型对应的最低 API）；不满足时设置项置灰、发送页文件夹磁贴点击只提示不支持，设备只能使用默认目录。
- **重启后激活**：应用启动时 `activateConfiguredReceiveDirectory` 激活当前自定义目录的持久授权；接收历史/详情页按路径读取文件时，`FileLocationUtil` 在无权限时会尝试激活文件所在目录 URI。
- **路径展示**：相对路径中的特殊目录段按当前语言映射为文件管理器显示名（`Huawei Share` → 华为分享，`HO_DATA_EXT_MISC` → 兼容应用数据）；官方未提供内部名到显示名的查询接口，映射表由应用维护。
- **失效回退**：自定义目录被删除、移动或授权被撤销时，`ensureReceiveDirectory` 回退默认目录、清除该设置并记录日志，设置页经变更通知同步刷新为默认目录；目录缓存按设置值比较，且命中时仍重新校验读写授权与路径存在，失效后下一次接收自动重新解析。
  写权限以隐藏探针文件的创建/删除结果为准：部分设备激活接口返回 `Operation not permitted` 但实际可写，不能据此误回退；
  授权被撤销时路径仍存在但探针写入失败，则回退默认目录，避免接收准备阶段才以“准备接收文件失败”收敛。
  LocalSend 接收（含纯文本放行后）、网页上传普通文件、MTA 文件接收或设置页会消费一次性回退提示，用 Toast 告知用户保存位置已改为默认目录。

## 2.2 文件夹接收（LocalSend 入站）

LocalSend 的文件夹传输是“多个文件 + `fileName` 带相对路径”（如 `Photos/2024/a.jpg`），协议没有目录对象。接收侧由 `model/transfer/ReceivedPath.ets` 解析：

- 只按 `/` 分段；`\` 在 OHOS 是合法文件名字符（上游 Windows 发送端已转 `/`）；
- 丢弃空段与 `.`；`..`、首字符 `/`、盘符路径、UNC 前缀直接拒绝；
- 出现 `.handysend-temp` / `.handysend-upload-part` 等应用临时区名时拒绝整个请求（避免相对路径与临时区/启动清扫重叠，或形成 temp/final 路径别名）；
- 每段经 `nativeSanitizeFileName` 净化；根目录在目标位置已有同名文件/目录时整体改名（如 `Photos` → `Photos (1)`），新文件夹不会与已有文件夹的内容混在一起；同一批次的同根名条目共用一个改名结果。根名不拆分扩展名（点号属于目录名）；
- 目录内文件名用 `uniquePath` 消歧，重名得到 ` (N)`；不同目录的同名文件互不影响；
- 单次 LocalSend 请求上限 2000 个文件（`MAX_RECV_FILES`），超过整包拒绝并给出文案。

`ReceiveTargets.prepareRecvTargets` 分两阶段：先规划全部最终路径并回写条目/草稿，再创建最终目录、空临时文件并注册路径目标。路径目标模式下 accept 前不持有 fd：临时文件创建后立即关闭，`registerRecvFileFd` 注册 `fd = -1`；
Rust 在上传到达时用 `O_NOFOLLOW` 打开临时路径，取得句柄后统一走 `FileUploadTarget::Stream` 由自有任务写入临时文件、按声明长度与可选 SHA-256 校验，
校验通过后 `rename` 提交到最终路径；提交成功后才上报 100% 进度并向 HTTP 层回 Ok（上游随后返回本次请求 200；会话全部文件终态时才发出 SessionEnd），
打开/写入/写入长度校验/flush/提交失败由上游返回 500，校验不匹配时不提交、不发 100%，回 Ok 交给上游返回 422 并保留 Pending 重试语义。因此大文件夹不会占用 N 个 fd，后台写入也不依赖 ArkTS 逐文件回调。

配套行为：

- 会话含目录时不弹整会话“保存到相册”（保存后文件会脱离目录）；单文件手动保存仍可用；
- 任务详情的文件名在目标确定后经批量 `updateSessionFileTargets` 回写为实际相对路径（含去重后缀与根目录改名，一次通知），文件夹摘要每个根的名称/路径同步为实际原子提交位置，与磁盘、接收历史一致；
- 取消/失败只删除临时文件与本次新建的空目录，已完成文件保留并补记历史；强杀恢复沿用会话草稿中的最终/临时路径，嵌套目录无需额外字段。

LocalSend 入站支持文件夹相对路径解析与目标注册；MTA 接收、网页上传按平铺文件名原子提交到最终路径。

## 2.3 文件夹发送（LocalSend 出站）

- 入口：发送页“文件夹”磁贴始终展示，保证空态六个入口与气泡六个入口的栅格完整；点击时按 `isFolderSelectionSupported()`（系统能力 `FolderSelection`，手机/平板需 API 26+、2in1 需 API 13+）判定，不具备能力只 Toast 提示“鸿蒙7.0以下设备不支持选择文件夹”，不拉起选择器。
  系统文件管理器的 `general.folder` 分享记录进入同一扫描/暂存链路。发送页空态为三列两行六个入口（文件/文件夹/下载/图库/粘贴/文本），添加文件气泡跟随同屏空态入口形态（三列两行或六列一行，见 [send-page-ui.md](send-page-ui.md) §6）；“下载”入口用文件选择器直接定位到 `Download` 目录。
  公共存储 URI 前缀与 Download 目录统一由 `utils/UserStoragePaths.ets` 提供，接收默认目录与发送“下载”入口共用同一常量，不各自硬编码。
- 普通文件发送方式：文档 Picker 返回的 `file://docs/...` 转换为本机路径后走 `pathSource = true` 路径模式，发送时不依赖暂存 fd；图库 `file://media/...` 仍用 fd。暂存句柄缓存受 `MAX_CACHED_STAGED_HANDLES` 限制，主要服务图库发送、校验和、网页分享与元数据复用，不改变文档发送方式。
- 大选择量暂存：选择器返回后先让出一帧，再一次性落暂存列表，URI 持久授权继续延后执行；文件大小/修改时间通过异步 stat 补全，暂存统计行在补全期间显示加载态。系统 Picker 自身序列化数百项选择结果的时间不受应用控制，应用侧只保证返回后不阻塞首帧。
- 补全期间点击发送：不发起也不占用发送状态，只提示“文件准备中，请稍后再点击发送”；准备完成后再次点击按正常流程发起，不会出现无任务却提示“该设备已有任务进行中”的状态。
- 暂存汇总：有文件夹条目时显示“N 个文件夹，M 个文件，大小”，其中 M 为文件夹内文件数与独立文件数之和；无文件夹时沿用“共 M 个文件，大小”。
- 扫描：`FolderScan` 递归 `fs.listFile` + `fs.stat`，逐段调用 `nativeSanitizeFileName`，跳过 `..`、绝对路径、应用临时区名与不可读项；单次上限为 `MAX_BATCH_FILES`。
- 暂存：一个文件夹只生成一个聚合条目（名称、文件数、总大小）；发送时展开为逐文件。
- 文件命名：`fileName = <根目录名>/<相对路径>`；发送条目的 `filePath` 为本机路径，`pathSource = true`，Rust 逐文件打开，不一次持有 N 个 fd。
- 文档 Picker 的 `file://docs/...` 也转本机路径走 `fd = -1`；图库 `file://media/...` 仍用 fd。`stagedHandles` 的空闲缓存受 `MAX_CACHED_STAGED_HANDLES` 限制，只服务普通文件空闲缓存，文件夹不占用。
- 路径回退：原生上传阶段路径模式条目因本地源文件打不开/读取失败时，该条目计入部分失败，同时进入返回结果的 `sourceFailedFiles`；发送链路只对这些条目以句柄模式重发一次。对端 HTTP 错误（如接收目录无权限或不存在导致的 500）不属于本地读取失败，不触发回退，避免对端重复收到发送请求。
  回退时打不开句柄的文件按单文件失败，不拖垮同批其余文件。整批仅一条文本消息时不参与回退——正文已随 `prepare-upload` 的 `preview` 送达，重发会造成重复消息；混合批次不展示预览，文本条目按普通文本文件参与回退。
- 上限：收发统一 `MAX_BATCH_FILES`；文件/图库选择器单次上限为 `MAX_PICK_SELECT_NUMBER`；发送数超过 `SOFT_WARN_BATCH_FILES` 软提示压缩，超过 `MAX_BATCH_FILES` 拒绝。
- 详情：任务详情不使用独立摘要卡；每个根文件夹在文件清单中一行，图标、名称、文件数量、状态与逐文件进度条和普通文件行同构，操作也走同一展开菜单（打开所在目录等）。文件夹行的属性位展示该根文件数量而非大小，大小由顶部总进度与详情区块承载；混合批次在同一点击范围内再逐条列出不属于文件夹的独立文件。
- 历史：文件夹与 >100 文件的批次在任务历史只存摘要（文件数/总大小/成功失败/失败名单）；混合批次保留独立文件条目，任务详情的文件夹按根各一行。接收历史每个根一条、独立文件逐条；打开所在目录交给系统文件管理器。
- MTA 不接收文件夹语义（MTA 接收会把 zip 条目压成末段名），发送侧阻止并提示；网页分享把 ZIP 条目名逐段清洗，保留目录。

## 3. 暂存区（staging）句柄与复用

`SendViewModel` 为暂存项保留只读句柄（`stagedHandles`，缓存上限为 `MAX_CACHED_STAGED_HANDLES`），用于避免同一批文件被反复 open：

| 使用方 | 复用方式 |
|---|---|
| 发送（`sendToDevice`） | `fs.dup(sourceFd)` 后交 Rust，Rust 取得副本所有权；Rust 以 pread 从文件头读取 |
| 校验和（`calculateChecksumsForFiles`） | `fs.dup(sourceFd)` 后读取前 `fs.lseek` 归位共享偏移 |
| 网页分享（`createShareLink` / `updateShareFiles`） | **借用**同一 fd 登记进文件表，不额外占用 |

`dup` 副本与暂存句柄共享文件偏移。发送链路在 Rust 侧用 `pread` 按显式偏移读取，既不推进也不依赖共享偏移，因此重发以及多目标并发复用同一句柄都不会读错位置；读取出错时上传立即中止并向发送侧报错，避免把截断内容当作完整文件发送。校验和链路仍走顺序读，读取前统一 `fs.lseek(fd, 0, SEEK_SET)` 归位。

网页服务的下载链路对每个文件自行 `dup` 副本、不取得所有权，因此可以借用暂存句柄。借用的句柄由暂存区负责关闭；`closeStagedHandle` 发现该文件仍在分享表（`isSharingPath`）时转入延迟关闭，待分享表更新成功（`flushDeferredHandles`）后再关闭，避免原生层读到已关闭的 fd。

句柄在 `dup` / 借用前会校验大小：若句柄已被关闭且编号被其他文件复用，大小不一致则回退按路径打开，防止发出错误内容。

句柄缓存达到上限后，其余条目在发送时按路径打开，功能不受影响、仅耗时增加。

## 4. 详情页缩略图

`FileEntryThumb` 自行打开句柄并用 `ImageSource` 按展示尺寸（约 80×80）解码成 PixelMap：

- 不把 `file://media/...` 直接交给 `Image`，否则失败时拿不到错误原因；
- 仅在该行滚入可视区时加载；首屏后 12 行按 90 ms 错峰预加载，滚动时缩略图已就绪；
- 不写磁盘任何缩略图缓存（大批量传图会显著增加应用占用空间）；
- 只对 Image Kit 可解码的图片格式（JPEG、PNG、GIF、WebP、BMP、SVG、ICO、HEIF、DNG、TIFF、AVIF 等；部分格式受系统版本与设备硬件影响）尝试解码；`image/*` 中系统不支持的格式（如 XCF、PSD）与文档等非图片条目直接回退类型图标，不发起必然失败的解码，也不会在缩略图阶段对这些条目的 Picker URI 触发授权激活；
- 解码失败显示类型图标，重新滚入可视区时重试；图片/视频加载中显示占位块，避免图标闪烁。

## 5. 详情页文件清单

文件清单首屏渲染 40 行，底部「还有 N 个文件，点击加载更多」每次追加 60 行（`SessionDetailViewModel.visibleFileCount`）。数百行的会话不会一次性建树，建行与解码开销分摊到用户操作中。

## 6. 任务历史存储

任务历史按段写入 Preferences（段大小、目标容量与硬上限见 `model/HistoryCapacity.ets`），单条会话包含全部文件明细（文件名、类型、大小、路径、校验和、阶段），体积随文件数线性增长；100 文件批次单条约 35-43KB，满段约 10.5MB。
写入时只序列化一次并直接写字符串，并输出 `历史段写入 <键> 条目=N 字符=M` 便于观测体积（字符数不等于 UTF-8 字节数）。
