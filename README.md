# LocalAppleAI

LocalAppleAI is a native SwiftUI client for streaming text generation on iPhone, iPad, Mac, Apple TV, and Apple Watch. Use Apple's system model where available, a paired iPhone, a server on your local network, or an OpenAI-compatible cloud endpoint. This first release is a dependency-free scaffold with extension points for MLX and GGUF runtimes.

## Platform support

| Platform | Minimum OS | On-device generation | Other routes | App layout |
| --- | --- | --- | --- | --- |
| iPhone | iOS 17 | Apple System Model on iOS 26+ with Apple Intelligence. Optional MLX or GGUF. | LAN, cloud. Serves paired Watch requests. | Stack with bottom composer |
| iPad | iPadOS 17 | Apple System Model on iPadOS 26+ with Apple Intelligence. Optional MLX or GGUF. | LAN or cloud | Adaptive split view |
| Mac | macOS 14 | Apple System Model on macOS 26+ with Apple Intelligence. Optional MLX or GGUF. | LAN or cloud | Three-column chat, settings, and memory inspector |
| Apple TV | tvOS 17 | Optional GGUF within 3B, 4-bit, memory, and short-context limits | LAN by default, then eligible local providers and cloud | Focusable cards and Siri Remote dictation |
| Apple Watch | watchOS 10 | Experimental, off by default. Requires a compatible driver and a sub-1B model within the tighter memory limits. | Paired iPhone first, then cloud | Native dictation and compact reply cards |

## Build and run

The package builds offline on macOS with Command Line Tools and Swift 6. Full Xcode, signing, credentials, model weights, and server access are unnecessary for package tests.

```sh
cd Packages/LocalAppleKit
swift build
swift test
```

Use Xcode 26 or newer and XcodeGen 2.49 or newer for the apps. From the repository root:

```sh
brew install xcodegen
xcodegen generate
open LocalAppleAI.xcodeproj
```

Choose `LocalAppleAI-iOS` for iPhone and iPad, `LocalAppleAI-macOS`, `LocalAppleAI-tvOS`, or `LocalAppleAI-watchOS`. For physical devices choose your signing team and, if needed, set `LOCALAPPLEAI_BUNDLE_ID` in `project.yml` before regenerating. The iOS and watchOS targets share that bundle-ID prefix. Pair and run both apps on the hardware to exercise Watch Connectivity.

In **Providers**, add the base URL, model ID as exposed by your server, and API type. For Ollama, use a base such as `http://studio.local:11434/v1`, an installed model ID, and **Chat Completions**. For a cloud endpoint, use an HTTPS base such as `https://api.openai.com/v1`, your model ID, and **Responses** or **Chat Completions**. Keys are stored in each device's Keychain, scoped to the configured URL. Bonjour lists services advertised as `_ollama._tcp` or `_openai._tcp`. Enter the URL manually when the server does not advertise.

Conversations live in memory for this phase. Endpoint settings stay on each device. The Codable conversation and request types can be reused by future SwiftData and CloudKit integration.

## Routing and memory

`CoreKit` defines `LLMProvider`, the routing policy, and the platform memory budgets. `CloudProviderKit` streams both OpenAI APIs through the same interface. `LocalEngineKit` runs Apple's system model and manages local backend residency and model files. `CompanionSyncKit` handles Watch Connectivity and Bonjour. `SharedUI` owns the observable chat state and reusable views. See the [architecture plan](docs/plans/2026-12-05-localappleai-architecture.md).

**Prefer local** checks eligible on-device providers, then LAN and cloud. On Watch it checks the paired iPhone before cloud, with eligible experimental watch-local providers considered when enabled. **Local only** limits selection to on-device and eligible companion or LAN providers. **Prefer LAN** checks LAN first. **Cloud only** and explicit provider selection restrict the candidates further. The route badge reports the selected provider and the Mac inspector exposes skipped candidates. Errors after a stream starts are displayed so the prompt is not automatically resent to another endpoint.

The local budgets cover model RAM, context, KV cache, and MLX allocator cache separately. Macs budget up to half physical RAM for model residency. iPhone and iPad cap resident models around one third of RAM, with extra headroom on larger iPads. Apple TV caps model RAM at the smaller of 30% of RAM or 2,048 MiB, context at 2,048 tokens, and KV cache at 128 MiB. Experimental Watch caps model RAM at the smaller of one sixth of RAM or 320 MiB, context at 512 tokens, and KV cache at 32 MiB. A GGUF driver's actual KV cost per token can lower the context further. These are conservative admission limits for app-managed models. Apple controls residency and context for its system model. Backgrounding and memory pressure release app-managed models.

## Add a local runtime

Put the following declarations in an **opt-in driver package** using Swift tools 6.2 or later. Keep the base package dependency-free. See [LocalEngineKit integration](Packages/LocalAppleKit/Sources/LocalEngineKit/README.md) for the manifest and runtime obligations.

For MLX on Mac, iPhone, and iPad, add package dependencies and link the three products in the driver target. The optional upstream Foundation Models integration trait is disabled because this driver uses the MLX APIs directly. [mlx-swift-lm manifest](https://github.com/ml-explore/mlx-swift-lm/blob/3.32.3/Package.swift)

```swift
// Package dependencies
.package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3", traits: []),
.package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),

// Driver-target dependencies
.product(name: "MLX", package: "mlx-swift"),
.product(name: "MLXLLM", package: "mlx-swift-lm"),
.product(name: "MLXLMCommon", package: "mlx-swift-lm"),
```

For llama.cpp on Mac, iPhone, iPad, and Apple TV, link `llama` in the GGUF driver target and add this binary target. The example archive has no watchOS slice. [llama.cpp XCFramework documentation](https://github.com/ggml-org/llama.cpp/blob/master/docs/xcframework.md)

```swift
.binaryTarget(
    name: "llama",
    url: "https://github.com/ggml-org/llama.cpp/releases/download/b5046/llama-b5046-xcframework.zip",
    checksum: "c19be78b5f00d8d29a25da41042cb7afa094cbf6280a225abe614b03b20029ab"
),
```

## 中文简介

LocalAppleAI 是面向苹果五端的原生大模型客户端。iPhone、iPad 和 Mac 可使用满足条件的 Apple 系统模型，Apple TV 默认优先找局域网服务，Apple Watch 优先借配对 iPhone 做本机推理。云端和局域网支持 OpenAI 兼容接口。打开 **Providers** 配置服务地址和模型，选 **Local only** 可禁止发送到云端。Swift 包可用命令行工具离线构建和测试。MLX、GGUF 运行时和模型权重由贡献者或本机用户按需接入。

The scaffold is available under the [MIT License](LICENSE). Model weights, upstream runtime licenses, and provider terms are separate. See [CONTRIBUTING.md](CONTRIBUTING.md) for the contributor workflow.
