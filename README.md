# HandySend（便捷快传）

基于鸿蒙原生实现的跨设备文件传输应用，兼容 LocalSend 协议与互传联盟（MTA）。

HandySend 通过 NAPI 桥接调用 Rust 编写的原生传输核心库，在 HarmonyOS 上实现局域网内跨设备
文件/剪贴板/文本/动态照片传输，并可与互传联盟设备经蓝牙发现 + Wi-Fi Direct 直连互传
文件、文本与动态照片，无需同一 Wi-Fi。

## 获取应用

从 [华为应用市场（AppGallery）](https://appgallery.huawei.com/app/detail?id=com.springtwr.handysend) 下载 HandySend（搜索"便捷快传"）。

应用详情与截图请在应用市场查看，本仓库面向开发与贡献。应用市场版本可能滞后于主分支，功能以当前分支为准。

## 功能

### 传输能力

- **文件与文件夹** — 发送/接收文件、图片/视频与文件夹（LocalSend 相对路径目录树），支持批量选择，任意阶段均可取消
- **动态照片** — 从图库选择 Live Photo，按对端品牌转换为 Google Motion Photo、鸿蒙 OpenHarmony、OPPO O-Live 或 vivo 单文件；接收端为 HarmonyOS HandySend 时可保存为鸿蒙动态照片
- **剪贴板与文本** — 通过系统安全控件读取剪贴板文本，或手动输入长文本发送；接收纯文本消息时可直接复制到剪贴板
- **原图选项** — 可选「发送原图」优先保留 HEIC 原始格式与高分辨率；关闭后由系统转换为兼容格式

### 传输方式

- **LocalSend v2** — 局域网自动发现，与 LocalSend 等兼容客户端互传
- **互传联盟（MTA）** — 与荣耀、小米、OPPO、vivo 等联盟设备经蓝牙发现 + Wi-Fi Direct 直连，无需同一 Wi-Fi
- **网页传输** — 生成二维码链接供浏览器下载；开启网页上传后也可上传文件或发送文本

### 接收与体验

- **接收管理** — 接收历史、批量管理、保存到系统相册、可配置自动确认请求
- **安全传输** — HTTPS 加密；可选 SHA-256 校验和验证完整性；基于指纹的图标化身份验证
- **收藏设备** — 收藏常用设备，快速发送
- **全场景适配** — 自动适配深色模式与手机/平板/2in1 响应式布局

## 与其他 LocalSend 客户端互传

HandySend 实现了 LocalSend v2 协议，可与以下客户端互相传输：

- [LocalSend](https://github.com/localsend/localsend) (Android / iOS / Windows / macOS / Linux)
- 其他兼容 LocalSend 协议的第三方客户端

确保所有设备连接到同一 Wi-Fi 网络即可自动发现。

## 与互传联盟设备互传

HandySend 实现了互传联盟（MTA）协议，可与联盟成员的「分享」功能互通，例如荣耀分享、小米互传、OPPO/一加/真我互传、vivo 互传等。

互传不要求双方在同一 Wi-Fi：设备先通过蓝牙低功耗（BLE）互相发现并交换连接凭据，再经 Wi-Fi Direct 直连完成 WebSocket 协商与 HTTPS/ZIP 文件传输。

## 已知限制

- **动态照片范围** — 双文件 Live Photo（如 Apple Live Photo、vivo X200 及更早机型）不合并，只发送静态主图；不生成 Apple Live Photo
- **对端识别** — 动态照片按品牌转换后，是否被对端相册识别为动态照片取决于机型与系统版本；LocalSend/网页使用 Google Motion Photo，部分桌面客户端只显示静态封面
- **MTA 验证范围** — 目前仅在荣耀、小米/Redmi、中兴设备上完成双向互传验证，其余品牌待验证
- **HEIC 与高分辨率** — API 26+ 开启「发送原图」声明 HEIC/CURRENT 保留原始格式与分辨率；关闭声明 JPEG/DEFAULT，由系统按需转码（如 HEIC 转 JPEG）并降采样到标准分辨率；系统兼容 JPEG 转码链路不支持保留高像素分辨率，因此无“JPEG + 原始分辨率”档位；API 24 没有 `preferredCompatibleMode`，开启时 HEIC 仍可能被系统转成 JPEG；API 23 及以下只能控制选择器原图按钮显示
- **相册保存状态** — 只记录曾经保存成功，无法检测用户之后是否从系统图库删除副本；同一路径重新接收后会按最新记录更新

## 技术栈

| 层级 | 技术 |
|------|------|
| UI 框架 | ArkUI (ArkTS) |
| 通信协议 | LocalSend v2 (HTTP/HTTPS + UDP 组播发现) |
| 互传联盟协议 | MTA（BLE 发现 + Wi-Fi Direct + WebSocket 协商 + HTTPS/ZIP 传输） |
| 原生桥接 | HarmonyOS NAPI |
| 原生传输核心 | Rust → `libhandysend_core.so` (HAR: `handysend_core`) |
| 媒体能力 | Media Library Kit（图库选择、动态照片读取与保存） |
| 构建工具 | Hvigor / DevEco Studio |

## 快速开始

本部分面向开发者，目标是**以最少的步骤验证代码可构建**。暂时跳过 Lefthook 等仅在提交代码时才需要的前置工具，不影响构建。

### 前置条件（必需）

- 系统：HarmonyOS 6.1.0（API 23）及以上；默认构建 targetSdkVersion 26.0.0
- [DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio/) (26.0.0+)
- Rust 工具链（含 `aarch64-unknown-linux-ohos` target；使用模拟器时另需 `x86_64-unknown-linux-ohos`）
- [ohrs](https://crates.io/crates/ohrs)（Rust NAPI 构建工具，`cargo install ohrs`）

### 最小构建步骤

1. 克隆仓库（含 submodule）
   ```bash
   git clone https://gitcode.com/springtwr/HandySend.git
   cd HandySend
   git submodule update --init
   ```

   submodule 指向 fork 仓库 `springtwr/localsend-ohos`，其默认分支即定制分支 `main`，克隆后无需额外操作。

2. 复制项目配置文件（**必须**）
   ```bash
   cp build-profile.example.json5 build-profile.json5
   cp .env.example .env
   ```

   `build-profile.json5` 是工程构建配置（版本控制中不含签名信息，故用 example 模板）；`.env` 供构建脚本读取 Rust 编译所需的环境变量，也可改用系统环境变量。

3. 配置环境变量 — 编辑上一步复制的 `.env` 文件，写入正确的变量路径，或直接将它们设置为系统变量。Windows 需额外处理 OHOS NDK 路径空格问题（`.env.example` 内有说明）。

4. 验证环境
   ```bash
   ohrs doctor
   ```

   `armv7` 一项显示 ✖ 可忽略：鸿蒙无 armv7 设备，本项目构建只使用 `arm64`（真机）与 `x86_64`（模拟器）。

5. 构建
   ```bash
   hvigorw assembleHap --mode module
   ```

   或在 DevEco Studio 中 Build → Make Project。首次构建包含 Rust 依赖拉取与完整编译，耗时较长；后续构建增量跳过，秒级完成。

### 可跳过项（提交代码或部署时才需要）

| 工具/步骤 | 说明 |
|------|------|
| 签名配置 | 仅部署到真机/模拟器时需要：File → Project Structure → Signing Configs（构建未签名 HAP 无需配置） |
| Lefthook / commitlint / gitleaks | Git Hooks，仅在 `git commit` 时触发，构建验证无需安装 |
| DevEco Code / DevEco Cli | 推荐但非必需（DevEco Code 已内置 devecocli） |
| 模拟器架构 (`x86_64`) | 仅在使用模拟器时配置 `OHRS_BUILD_ARCHS=arm64,x86_64` |

> 完整构建指南（环境变量详解、跨平台配置、故障排除等）见 [docs/BUILD.md](docs/BUILD.md)；开发流程（分支、submodule 工作流、上游升级）见 [docs/DEVELOPMENT_WORKFLOW.md](docs/DEVELOPMENT_WORKFLOW.md)。

## 参与贡献

欢迎提交 Issue 与 Pull Request！详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 赞助

觉得好用的话可以给开发者赞助一点 token，助力项目更好发展：

- 爱发电：<https://ifdian.net/a/springtwr>
- 微信赞赏：扫描下方赞赏码

<img src="docs/images/wechat_sponsor.png" alt="微信赞赏码" width="240">

## 协议

本项目基于 [Apache License 2.0](LICENSE) 开源。

## 致谢

- [LocalSend](https://github.com/localsend/localsend) — 优秀的跨平台局域网传输工具，HandySend 的协议参考与核心实现
- [NekoShare](https://gitcode.com/loar/NekoShare) — HandySend 最初的起点，项目最早基于 NekoShare 修改与扩展；其构建鸿蒙应用的流程为 HandySend 提供了重要参考
- [CatShare](https://github.com/kmod-midori/CatShare) — 互传联盟（MTA）协议的开源实现，HandySend 的 MTA 收发流程、消息格式与 taskId/id 字段约定均以其为对照参考（MIT，Copyright 2025 Midori Kochiya）
- [EasyShare](https://github.com/HotKids/EasyShare) — 基于 CatShare 重构的互传联盟实现，HandySend 的 MTA 品牌图标资源取自该项目（MIT，Copyright 2025 Midori Kochiya）
- [OPPOShareReceiver](https://github.com/testmybest/OPPOShareReceiver) — 互传联盟协议解析与设备信息字段约定的参考实现（GPL-3.0）
- [Petrelgram](https://github.com/miramira8295/Petrelgram) — 鸿蒙动态照片选择、导出与保存流程的参考实现（Apache-2.0）
- [OpenHarmony multimedia_media_library](https://github.com/openharmony/multimedia_media_library) — 鸿蒙媒体库动态照片尾标与组合文件格式的官方实现参考（Apache-2.0）
- [HarmonyOS-LivePhoto-Converter](https://github.com/AsBrings/HarmonyOS-LivePhoto-Converter) — 动态照片尾标与 mdta 元数据生成的参考
- [AnimPhoto](https://github.com/ylin314/AnimPhoto) — OPPO / vivo 等品牌动态照片元数据与目标格式写入的参考
- [MotionPhoto2](https://github.com/PetrVys/MotionPhoto2) — Google Motion Photo v2/v3 结构与转换的参考
- [LivePhotoBox](https://github.com/LengxiQwQ/live-photo-box) — 跨品牌动态照片协议解析与转换的参考
