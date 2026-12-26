# Project skills

Use the matching project skill in `.agents/skills/` first. Add specialists only as needed. Follow the user and repository rules.

| Skill | Use here for |
|---|---|
| `chat-buddy-ios-demo-development` | Product authority, existing cloud client, offline outbox, backup migration and TestFlight evidence |
| [github-actions](skills/github-actions/SKILL.md) | iOS CI workflow design and debugging |
| `swift-concurrency` | Structured concurrency, actor isolation, Sendable, and async migration |
| `swiftui-navigation` | NavigationStack, routes, deep links, and state restoration |
| `ios-accessibility` | VoiceOver, Dynamic Type, accessibility semantics, and UI audits |
| `swiftui-performance` | SwiftUI performance diagnosis and profiling |
| `swift-testing` | Swift Testing and XCTest design, migration, and failure diagnosis |
| `ios-26-platform` | iOS 26 platform APIs, Liquid Glass adoption, and SDK availability boundaries |
| `ios-hig` | Apple Human Interface Guidelines for iOS layout, controls, navigation, and typography |

Keep reusable local knowledge here. Link clients to the maintained source, never an archived copy. Start with focused checks.

## Bundled GitHub Actions references

The community `github-actions` 1.0.0 skill card uses an older `artifact/`
layout. Keep that source unchanged; use these existing sibling documents:
[setup](skills/github-actions/setup.md),
[workflow patterns](skills/github-actions/workflow-patterns.md),
[security](skills/github-actions/security-model.md),
[debugging](skills/github-actions/debugging-playbook.md),
[releases](skills/github-actions/release-patterns.md), and
[performance](skills/github-actions/performance-tuning.md).
The [Skill entry](skills/github-actions/SKILL.md) also lists the correct paths.
