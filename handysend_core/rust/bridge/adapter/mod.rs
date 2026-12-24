//! 适配器模块——将部分上游 localsend 类型适配为桥接层事件/错误/DTO。
//!
//! 按事件源组织文件：
//! - `server.rs`：ServerEventV2 → 桥接层事件（InternalEvent 由 `bridge/server.rs` 处理）
//! - `multicast.rs`：DiscoveryEvent → 桥接层事件
//! - `client.rs`：ClientError → BridgeError/JSON 转换（请求构造在 `bridge/client.rs`）
//! - `types.rs`：DTO 定义 + 上游↔DTO 转换
//!
//! 事件变体变更时先修改对应适配文件；桥接层其余模块仍直接引用 localsend 类型，
//! 同步上游版本时需检查这些调用点，编译器通过 match 穷尽检查引导事件适配。

pub mod client;
pub mod multicast;
pub mod server;
pub mod types;
