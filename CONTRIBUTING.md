# Contributing to LocalAppleAI

1. Use a focused branch and make changes in the relevant Swift package module or the platform app. Follow the [architecture plan](docs/plans/2026-12-05-localappleai-architecture.md) for routing and memory rules.
2. In `Packages/LocalAppleKit`, run `swift build` and `swift test`. Tests should use injected transports and test stores so they work without model weights, credentials, or live services.
3. For app changes, regenerate with `xcodegen generate` from the root. Build the affected Xcode schemes and note which platform and SDK you used. Verify Watch Connectivity on a paired iPhone and Apple Watch when changing the relay or its app configuration.
4. Run `git ls-files -z -- '*.swift' | xargs -0 xcrun swift-format lint --strict`. Format changed Swift files with `xcrun swift-format format --in-place <file>`.
5. Use a Conventional Commit such as `fix(cloud): handle incomplete response streams`. In a pull request, describe the behavior change, reproduction steps, and verification results. For an optional runtime, include supported platforms, memory requirements, and the dependency or artifact version.

Never commit API keys, local endpoint credentials, signing assets, downloaded model weights, generated `.xcodeproj` files, or `.build` contents. Keep new runtime dependencies opt-in and use synthetic test data.
