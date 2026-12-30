# 应用沙箱目录与路径约定

> 隶属架构文档；项目全貌见 [ARCHITECTURE.md](../ARCHITECTURE.md)。本主题记录应用私有目录的
> 来源约定、尾斜杠约定、冷启动清理入口，以及 Rust 侧路径拼接的输入约定。

## 1. 目录来源

| 用途 | 来源 | 尾斜杠 |
|---|---|---|
| 发送文本 | `SendRepository.sendTextDir()` | 有 |
| 发送缩略图 | `SendRepository.sendThumbnailDir()` | 有 |
| 接收文本 | `ReceiveTargets.recvTextDir()` / `ensureRecvTextDir()` | 前者有，后者无 |
| 接收临时目录 | `ServerRepository.getReceiveCacheDir()` | 有 |
| Rust save_dir | `ServerRepository.getReceiveSaveDir()` | 有 |
| 网页上传暂存 | `WebShareRepository.webUploadStageDir()` | 有 |
| MTA 接收预览缩略图 | `MtaReceiveService` 文件内 `mtaThumbnailDirOf()` | 无 |
| 诊断日志 | `DiagnosticLogService` 文件内 `logDir()` | 无 |
| 会话草稿 | `SessionDraftStore.sessionDraftDir()` | 无 |
| 动态照片发送缓存 | `cacheDir/live_photo_send`（`LivePhotoPreparer.ets`、`MtaSendAdapter.ets` 内字面量拼接，尚无统一函数） | 无 |
| 动态照片保存/拆分缓存 | `cacheDir/live_photo_save`（`GallerySaveService.ets` 内字面量拼接，尚无统一函数） | 无 |
| 动态照片接收预览缓存 | `cacheDir/live_photo_inbox`（`ReceiveRepository.ets`、`MtaReceiveService.ets` 内字面量拼接，尚无统一函数） | 无 |

会话草稿目录位于 `filesDir/session_drafts/`，保存强杀恢复数据；它属于持久目录，不参与冷启动清理，恢复流程在处理完草稿后会删除对应文件。

除以下当前例外外，业务代码不得自行拼接 `filesDir` / `cacheDir`；新增目录必须复用上表函数，不得沿用现状例外直接拼接。
当前例外：动态照片缓存的 `live_photo_send` / `live_photo_save` / `live_photo_inbox` 及 `split_*` 临时子目录、
设置页微信赞赏码临时文件 `cacheDir/wechat_sponsor.png` 与诊断日志导出临时目录/ZIP（带时间戳）仍由调用处直接拼接；
改动这些目录约定时需同步全部引用位置。只读的容量查询可直接使用 `filesDir` / `cacheDir` 本身，不涉及子目录拼接。
运行期读取与冷启动清理共用带 `context` 的纯路径变体，避免两套判定规则：

- `ServerRepository` 文件内的 `receiveSaveDirOf(context)` / `receiveCacheDirOf(context)`；
- `SendRepository` 文件内的 `sendThumbnailDirOf(context)` / `legacySendDirOf(context)`。

## 2. 拼接约定

- ArkTS 目录函数默认返回带尾斜杠，调用方直接 `dir + fileName`；`ensureRecvTextDir()`、`mtaThumbnailDirOf()`、`logDir()` 等不带尾斜杠，调用方使用 `dir + '/' + name`，函数注释中注明。
- Rust 侧 `save_dir` 依赖尾斜杠（`format!("{}{}", save_dir, name)`）；MTA `target_dir` 使用 `format!("{target_dir}/文件名")`，对应 ArkTS 不带尾斜杠的目录。
- 一次性导出（诊断日志 ZIP、临时解包目录）使用带时间戳的独立路径，不纳入固定目录。

## 3. 冷启动清理

`EntryAbility` 冷启动清理分两处执行，均由进程内一次性守卫保证同一进程只执行一次（Ability 重建不重复清理）；再次拉起走 `onNewWant` 不触发。`loadContent` 完成回调内的延迟清理定时器在窗口销毁时取消，取消时守卫不置位，重建后可补执行；MaterialIcons 字体注册不属于清理守卫，Ability/窗口重建仍会重新注册。

| 清理函数 | 目录 | 说明 |
|---|---|---|
| `cleanLivePhotoCaches`（`onCreate`） | `cacheDir/live_photo_send/`、`cacheDir/live_photo_save/`、`cacheDir/live_photo_inbox/` | 动态照片临时目录；当前进程预处理缓存非空时跳过 |
| `cleanupSendDirWithContext`（`loadContent` 完成回调内延后执行） | `cacheDir/send/` | 发送缩略图缓存 |
| 同上 | `filesDir/send/` | 旧版本手动文本暂存，全量删除 |
| `cleanupReceiveCacheDirWithContext`（同上） | `cacheDir/receive/` | 接收临时/回退文件 |
| 同上 | `filesDir/HandySend/` | 当前 TLS 身份目录；清理旧版本接收残留，保留身份文件 |
| `cleanupMtaThumbnailDirWithContext`（同上） | `cacheDir/mta_thumb/` | MTA 接收预览缩略图 |

MTA 接收预览缩略图仅供确认阶段展示，冷启动清理不影响接收主流程；会话历史中的预览路径可能因缓存清理而失效，属于临时预览的正常降级。

## 4. 运行期清除缓存

设置「更多 → 缓存」由 `service/CacheCleanupService.ets` 执行，清理范围：

| 目录 | 说明 |
|---|---|
| `cacheDir` 根目录内全部条目 | 发送缩略图、接收回退、MTA 预览、网页上传暂存、诊断日志导出临时文件、动态照片临时目录等 |
| `filesDir/send/` | 旧版本手动文本暂存残留 |

清除缓存不新增目录，直接清空 `cacheDir` 根目录内的全部条目（保留根目录本身）；这是唯一对缓存根目录整体操作的写路径。设置页入口行右侧展示当前缓存大小，清理完成后返回实际释放的字节数，并以「已清除 xx 缓存」提示；无缓存时点击入口直接提示「没有需要清理的缓存」，不打开确认弹窗。

存在未终结传输会话（`hasActiveTransferSessions`）时拒绝清理，避免删除仍在使用的缩略图或暂存文件。设置、会话草稿、收发文本、接收目录、持久诊断日志文件（`filesDir/diagnostics/`）与 `filesDir/HandySend/`（TLS 身份及旧版接收残留）不在清理范围内；后者由冷启动清理处理。
