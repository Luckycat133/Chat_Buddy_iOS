# Curated Project Skill Routing

This repository keeps task-specific Skills in .agents/skills. Codex and Claude entry directories point to the same project-owned copies where links are present.

This table records the Skills reviewed or added by the 2026-09-11 audit; it does not remove or replace other project-owned Skills already present in the repository.

Load only the Skill whose trigger matches the current task. A Skill may be reused by several projects, and this project may use several Skills. Existing repository instructions and the user's current request take priority over a Skill.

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

## Maintenance rules

- Keep domain and implementation Skills in the project instead of the global Codex Skill directory.
- Preserve project-specific Skills as the source of truth; do not replace them with an archived global copy.
- Prefer links for IDE-specific discovery so Codex and Claude read the same maintained content.
- Add or expand a Skill only when it captures repeatable project knowledge that is not already clear from code or repository documentation.
- For small changes, run focused checks first and expand testing only when failures, risk, or new scope justify it.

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
