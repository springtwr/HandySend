# 动态照片传输

> 本文是 `docs/ARCHITECTURE.md` 的实现细节子文档，回链主文档「统一会话引擎」与「Rust NAPI 层」章节。

## 范围

HandySend 只在 HarmonyOS 上运行。动态照片能力用于跨品牌 MTA 传输与 LocalSend/网页兜底，不覆盖鸿蒙设备之间的传输（该场景由华为分享承担），也不生成 Apple Live Photo。

发送能力只覆盖单文件动态照片。双文件动态照片（同目录同名图片 + MP4/MOV，如 Apple Live Photo、vivo X200 及更早机型）不合并，发送时只保留静态主图。

## 格式核心

Rust `handysend_core/rust/bridge/livephoto/` 提供与 UI、协议无关的字节级能力：

- `inspect`：识别单文件动态照片并返回图片/视频偏移与封面时间。
- `split`：按偏移拆出图片与视频，不重编码。
- `write_google`：JPEG + 追加 MP4 + Motion Photo XMP（含可选 MicroVideo 字段）。
- `write_openharmony`：图片 + 追加 MP4 + 60 字节 OpenHarmony 尾标；JPEG 主图写入前移除旧的动态 XMP，避免输出同时带尾标与 XMP 两套标记。
- `write_oppo`：JPEG + O-Live XMP + EXIF UserComment + 追加 MP4。
- `write_vivo`：JPEG + VCamera XMP + `cameralbum!` 边界 + MP4 + vivo UUID 盒。

当前识别四类单文件：

| 类型 | 结构 | 识别依据 |
|---|---|---|
| Google Motion Photo | JPEG/HEIF + 追加 MP4 + XMP | JPEG EOI 后或 HEIF 顶层盒后的第二个 `ftyp`，XMP 可读封面时间 |
| OpenHarmony | 图片 + 追加 MP4 + 60B 尾标 | 末尾 20B 以 `LIVE_` 开头 |
| OPPO O-Live | JPEG + XMP + EXIF + 追加 MP4 | JPEG EOI 后的 `ftyp` |
| vivo 新单文件 | JPEG + XMP + 边界 + MP4 + UUID 盒 | JPEG EOI 后的 `ftyp` |

OpenHarmony 尾标固定为 20B 版本 + 20B 播放区间 + 20B 视频大小；`LIVE_` 的数值为视频字节数 + 版本标签长度，详见 `moving_photo_file_utils.cpp`。

NAPI 导出动态照片原始函数 `nativeLivePhotoInspect` / `nativeLivePhotoSplit` / `nativeLivePhotoSplitSync` / `nativeLivePhotoWriteGoogle` / `nativeLivePhotoWriteOpenharmony` / `nativeLivePhotoWriteOppo` /`nativeLivePhotoWriteVivo`，由 `NativeBridge.ets` 封装为 ArkTS 接口（除 OpenHarmony 写入封装名为 `nativeLivePhotoWriteOpenHarmony`、与原始导出大小写不同外，其余同名）。

## 发送来源

`entry/src/main/ets/service/livephoto/LivePhotoService.ets`：

- 图库来源通过 `PhotoKeys.PHOTO_SUBTYPE == MOVING_PHOTO` 判断，并用 `requestMovingPhoto` 的 `HIGH_QUALITY_MODE` + `requestContent(image, video)` 导出；高质量模式拿不到有效视频时回退 `FAST_MODE`。`requestContent` 传 `file://` URI，不传裸路径。
- 文件夹、接收历史、文件选择器等磁盘来源先经 `normalizeFileLocation` 取本机路径，再探测单文件动态照片。
- 探测只看文件头 `LIVE_PHOTO_PROBE_HEAD` 范围内的 XMP 标记与末尾 `OPENHARMONY_TRAILER_LEN` 的 `LIVE_` 尾标，避免对普通图片做整文件解析；HEIF 的 XMP 可能位于 `mdat`，不走头部探测，直接交给 Rust 按容器结构检测。命中后才交给 Rust `inspect` 做完整校验，并在发送前拆出图片/视频。
- Google/OPPO/vivo 的单文件格式要求 JPEG 主图；HEIC 主图用 Image Kit 解码并重编码为 JPEG。OpenHarmony 目标在源为 HEIC 时保留 HEIC 主图，不做多余转码。
- 输出文件名保留源文件主干，只按目标格式追加正确扩展名：OpenHarmony 在源为 HEIC 时保留 `.heic`，其余目标为 `.jpg`；不追加 `MP` / `_oppo` / `_vivo` / `.live` 等品牌后缀。
- 磁盘来源的封面时间经 `inspect` 的 `stillTimeMs` 传入目标写入；图库来源读取 `PhotoKeys.COVER_POSITION`（微秒）并换算为毫秒。

图库选择器的原图策略由设置页「发送原图」开关控制（默认开启），选项构造集中在 `utils/GallerySelectOptions.ets` 的 `applyGalleryCompatibleOptions`：

- 开启时：`assetCompatibleCapability.supportedHighResolution = true`（API 24+）声明支持高分辨率资产，避免高像素照片被系统降采样到约 1200 万像素；
  API 26+ 再增加 `supportedMimeType: ['image/heic']` 与 `preferredCompatibleMode = PreferredCompatibleMode.CURRENT`，声明支持 HEIF 且不做转码，图库选择器「选项 → 格式」随之显示为「当前格式」，返回原始格式与分辨率。
- 关闭时：`supportedHighResolution = false` 只接受标准分辨率；API 26+ 增加 `supportedMimeType: ['image/jpeg']` 与 `preferredCompatibleMode = PreferredCompatibleMode.DEFAULT`，由系统按资产兼容性按需转码（HEIC 等不兼容格式转 JPEG，高像素降采样到标准分辨率），不强制把所有已兼容格式统一转成 JPEG（不采用 `COMPATIBLE`）。动态照片仍按动态照片链路识别与发送，仅主图格式随系统兼容转换（HEIC 转 JPEG）。
- 图库选择器底部的「原图」勾选框只控制按钮显示、不改变返回内容：API 24+ 已由开关与能力声明决定结果，统一设为 `isOriginalSupported = false` 不显示；API 23 及以下无能力声明，保留开关控制按钮显示的行为。
- 能力判断遵循官方运行时兼容方式：先用 `sdkApiVersion` 前置短路，再调用 `deviceInfo.apiAvailable(...)` 确认；API 26 以下传整数版本号，API 26 及以上传字符串版本号（如 `'26.0.0'`）。
- 低版本按 `sdkApiVersion` 逐级判断。API 24 有高分辨率声明，但没有 `preferredCompatibleMode` 与 `supportedMimeType`，开启时 HEIC 等原始格式仍可能被系统转成 JPEG；API 23 及以下该开关只控制选择器原图按钮显示。
- 系统 `COMPATIBLE` / `DEFAULT` 兼容 JPEG 转换会把高像素图片降采样到约 1200 万像素，`supportedHighResolution` 在该转码链路不生效（仅在原图 `CURRENT` 链路有效）；保持原始分辨率只能使用原图档的原始格式，因此设置仅保留当前两态开关，不提供“JPEG + 原始分辨率”档位。
- 设置只影响之后从图库选择的文件，已暂存项保持选择时的数据。

原图模式下，暂存列表与发送清单用媒体库 `DISPLAY_NAME` / `MEDIA_SUFFIX` / `SIZE` 覆盖选择器 URI 的兼容显示名与大小；实际发送仍使用 URI 指向的文件。图库动态照片在暂存列表缩略图右下角显示「动态」角标；列表大小仍取媒体库主图大小（不含视频），发送预处理生成的单文件总大小以任务详情为准。
选择器启用 `isMovingPhotoBadgeShown`（API 22+）并读取 `movingPhotoBadgeStates`，资产被转成兼容图时仍可标记动态照片。

## 发送目标

发送前动态照片预处理按低并发（`LivePhotoPreparer.ets` / `MtaSendAdapter.ets` 的 `LIVE_PHOTO_PREPARE_CONCURRENCY`）执行；暂存阶段已标记为普通图库图片的条目会跳过媒体库 subtype 查询，避免图片数量多时逐张往返媒体库。同一源文件与同一目标格式的生成结果会缓存，连续发送/分享到相同目标时复用；暂存清空时丢弃缓存。
导出/拆分出的图片与视频中间文件在目标写入后删除，发送/保存/接收临时目录在冷启动时清理。

### MTA

`MtaSendAdapter.startMtaSend` 在构建发送清单前调用 `prepareLivePhotos`，按对端品牌自动选择：

| 对端品牌 | 目标格式 |
|---|---|
| 荣耀 | OpenHarmony 尾标 |
| OPPO / 一加 / realme | OPPO O-Live |
| vivo | vivo 新单文件 |
| 小米 / 三星 / 未知 | Google Motion Photo |

单文件动态照片生成目标单文件并替换原发送条目；双文件动态照片只保留静态主图；生成失败保留原条目，不阻断发送。

### LocalSend 与网页

LocalSend 发送在 `SendViewModel.sendToMultipleDeviceInline` 中统一使用 Google Motion Photo，不按设备型号选择目标格式。网页下载在 `WebShareRepository.createShareLink` 中同样生成 Google 单文件，浏览器/PC 可直接下载。

发送预处理对文件夹与接收历史来源同样生效：先识别磁盘上的单文件动态照片，拆分后重写；图库来源仍走系统 MovingPhoto 导出。生成结果只替换本次发送清单，不修改预准备缓存，避免同一批文件发给不同设备时串格式。

生成的缓存文件只用于实际发送；MTA、LocalSend 与网页下载三条链路在构建会话文件描述符时都优先取预处理前的原始定位（`SendFileItem.originalPath` / `TransferFileDescriptor.originalPath`/ `ShareFileProfile.originalPath`）。
因此任务详情与历史记录绑定原始图库 URI 或磁盘路径：图库来源的「打开所在位置」按既有规则置灰，缓存清理后也不会留下失效路径。

## 接收与保存

MTA 接收在 `MtaReceiveService.collectMediaFiles` 中、LocalSend 在 `ReceiveRepository.finishReceiveSession` 中检测单文件动态照片；其余入口（如网页上传）由相册保存前的统一兜底检测覆盖：

- 拆到 `cacheDir/live_photo_inbox/` 的图片与视频；
- 以单个 `MediaFileInfo` 携带 `liveVideoPath` / `liveStillTimeMs`；
- 保存流程按 `MOVING_PHOTO` 资产写入，即鸿蒙动态照片；
- 拆分失败时保留原文件，按普通图片/视频处理。

`GallerySaveService` 对带 `liveVideoPath` 的媒体项使用 `MediaAssetChangeRequest.createAssetRequest(... subtype: MOVING_PHOTO)`，再分别 `addResource` 图片与视频；仍沿用 SaveButton 临时授权，不申请常驻相册权限。

`saveMediaToGallery` 写入前统一兜底检测：尚未拆分的单文件动态照片经 `prepareMediaFileForGallery` 拆出图片/视频后再保存。MTA、LocalSend、网页上传与任务详情/接收历史的单条保存因此共用同一转换路径；普通图片或拆分失败时保持原图保存。

## 限制

- 对端相册是否识别取决于品牌、机型与系统版本，MTA 协议不提供能力协商或播放回执。
- 只有 OpenHarmony 目标保留 HEIC 主图；Google/OPPO/vivo 目标会把 HEIC 主图转成 JPEG，LocalSend/网页统一走 Google 目标，因此收到的仍是 JPEG 主图的动图文件。
- 双文件动态照片只发送静态主图，不做合并；vivo X200 及更早机型、Samsung SEF、Apple Live Photo 的单文件重建尚未实现。
- 动态照片输出文件名只保留源文件主干和正确扩展名，不追加 `MP` / `_oppo` / `_vivo` /`.live`；部分厂商图库若依赖文件名约定辅助识别，需要真机回归。
- 文件选择器只能拿到磁盘文件：若选中的是从图库导出的 HEIC 静图（无内嵌视频），无法生成实况照片；需要视频时请从图库选择 MOVING_PHOTO 资产。
- API 24 没有 `preferredCompatibleMode` / `supportedMimeType`，开启「发送原图」时 HEIC 仍可能被系统转成 JPEG；普通非动图 HEIC 走 URI fd 也可能只拿到兼容 JPEG，取原始字节需另走 `MediaAssetManager.requestImageData` 高质量链路。API 26+ 按开关声明 HEIC/JPEG 兼容能力与 CURRENT/DEFAULT 后，开启返回原格式，关闭由系统按需转码（高像素降采样到标准分辨率）。
- OPPO EXIF 当前使用最小 UserComment 结构，不保留源图原有 EXIF/GPS。
- HEIC 主图转 JPEG 会丢失部分 HDR/EXIF 信息，后续需要画质优先路径。
- 发送生成的临时文件位于应用缓存，当前未做按会话清理。
- 手动样本回归：将 `HANDYSEND_LIVE_PHOTO_SAMPLES` 指向样本目录后运行 Rust livephoto 用例，会逐个识别并拆分样本；样本不入库，避免仓库体积膨胀。
