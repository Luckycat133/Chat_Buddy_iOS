# Chat Buddy iOS
产品、云同步、离线、备份导入和 TestFlight 先读 [iOS 技能](.agents/skills/chat-buddy-ios-demo-development/SKILL.md) 和当前检出参考。平台问题按[路由](.agents/SKILLS.md)选择。托管 Demo 以云端为准，保留旧数据可读，勿按旧端口、直连或 UserDefaults 示例恢复本地 AI 权威。

按[开发指南](docs/DEVELOPMENT.md#simulator-commands)核实现有模拟器、CI 测试目标和 Keychain 签名。编译看完整 xcodebuild 的 BUILD SUCCEEDED，SourceKit 单文件可能误报。UI、后端、APNs 分别验证。

## iOS 26 / SwiftUI
- Xcode 自动同步 Swift 源文件，勿手改 .xcodeproj/project.pbxproj。
- **iOS 26 `@MainActor` 与 Actor**：不要在 `actor` 上写 `static let default`（actor 默认 nonisolated 初始化）；不要在 `@State` 初始化阶段读 `@Environment`（改用 `.onAppear` / `.task` 同步）；在 `body` 内用 `@Bindable var foo = foo` 从 `@Environment` 的 `@Observable` 取绑定。
- **Liquid Glass & API 细节**：`.glassEffect(.regular.interactive())` 必须带括号作方法调用；颜色转换用 `UIColor`（iOS 无 `NSColor`）；数组 `remove(atOffsets:)` 需 `import SwiftUI`；`DateFormatter`/`NumberFormatter` 须用 `private static let` 缓存，勿放在计算属性里反复创建。
- **OLED 深色模式漏判**：仅判断 `themeManager.mode == .dark` 会漏掉“跟随系统深色”，必须结合 `@Environment(\.colorScheme)` 联合判定。
- **存储 Key 命名例外**：多数 `UserDefaults` Key 带 `chat-buddy:` 前缀，但 `chatSessions` 和 `personas.custom` **无前缀**——修改读写逻辑时切勿擅自加前缀，否则存量会话与自定义角色会全部“消失”。
- **非隔离析构与测试**：`CloudAppState`、`ToolExecutorService`、`LegacyImporter` 等类型在 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` 下保留 `nonisolated deinit` 以避免异步释放双释放；新增行为测试放在 `Chat_Buddy_iOSTests/`（Swift Testing / XCTest，Xcode 自动同步，无需改 `project.pbxproj`），并发网络桩使用 `X-Stub-Session-ID` 隔离而非全局可变状态；大型视图/入口/SSE 客户端按 `+Extension.swift` 拆分。

[目录、环境注入、存储 Key、Web 映射及历史](docs/agent-reference.md)
