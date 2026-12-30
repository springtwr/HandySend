# Rust 核心层测试

> 隶属测试体系，测试策略概述见 [../ARCHITECTURE.md](../ARCHITECTURE.md)；ArkTS 侧设备端测试见
> [instrument-test-guide.md](instrument-test-guide.md)。

Rust 核心层测试在 Linux 开发机上直接运行 `cargo test`，无需真机、无需 NAPI 运行时。三层测试均已注册为 hvigor 任务，位于 DevEco Studio 侧边 hvigor 工具面板：**HandySend → handysend_core → 任务 → 其它**。

| 层级 | 覆盖范围 | hvigor 任务 | 手动命令（在对应目录执行） |
|---|---|---|---|
| 桥接层单元测试 | 不依赖 NAPI 运行时的逻辑函数（类型转换、序列化、哈希、状态操作等），含 `BridgeEvent` 全变体序列化字段契约（防 ArkTS/Rust 契约漂移） | `hvigorw RustTestUnit -p module=handysend_core` | `cd handysend_core && cargo test --target x86_64-unknown-linux-gnu --no-default-features --lib` |
| 桥接层集成测试 | 事件管道、配置矩阵、NAPI 封装完整性 guard（见「桥接层集成测试套件」） | `hvigorw RustTestIntegration -p module=handysend_core` | `cd handysend_core/tests && cargo test --target x86_64-unknown-linux-gnu` |
| 上游 localsend crate 测试 | 协议、HTTP 服务器/客户端、发现、加密等 | `hvigorw RustTestUpstream -p module=handysend_core` | `cd handysend_core/third_party/localsend && cargo test --target x86_64-unknown-linux-gnu -p localsend --features crypto,discovery,http,multicast` |

## 参数与配置说明

- `--target x86_64-unknown-linux-gnu` 覆盖父级 `handysend_core/.cargo/config.toml` 硬编码的 `x86_64-unknown-linux-ohos` 交叉编译目标；Cargo 会沿目录树向上查找配置，不显式指定 native target 则测试无法运行。`-p localsend` 限定只运行 core crate 的测试，不加则运行 workspace 全部成员。
- `--no-default-features` 关闭 napi feature，避免链接 OHOS NDK（`hilog_ndk.z` 等）；`--lib` 只测试库代码，排除集成测试二进制。
- `handysend_core/tests` 是独立 crate（不在 `handysend_core` 主 workspace 中），必须从该目录运行，且不继承主 crate 的 profile。
- 桥接层单元测试含 RSA-2048 密钥生成用例；`handysend_core/Cargo.toml` 与 `handysend_core/tests/Cargo.toml` 均对 `rsa`、`num-bigint-dig` 设置 `opt-level = 3`，否则单次密钥生成需十余秒、全量运行需分钟级，优化后降至秒级。该设置只作用于这两个第三方 crate，项目自身代码仍为 unoptimized。
- 部分组播/发现测试在无网络接口的环境中可能 skip，属正常现象。

## 桥接层集成测试套件

| 测试套件 | 覆盖内容 |
|---|---|
| `server_flow` / `client_flow` / `discovery_flow` / `mta_flow` | 经 `event_tx`/`event_rx` 直接消费事件流，无 mock、无轮询；`server_flow.rs` 含 `create_server` 持久化写入 save_dir 用例 |
| `config_matrix.rs` | HTTPS/PIN/校验和开关、多接收者并发、多文件传输、文本消息仅预览 204、进度序列、接收方会话别名取消、协议安全边界 |
| `napi_guard.rs` | 校验 `index.d.ts` 导出与 `NativeBridge.ets` 封装差集，以及 `NativeTypes.ets::parseNativeEvent` 与 Rust `BridgeEvent` 序列化的跨层事件契约 |
