# LocalAppleAI 架构设计与第一阶段实施方案

- 日期：2026-12-05
- 定位：开源、原生 SwiftUI、面向 Apple 五端（iOS / iPadOS / macOS / tvOS / watchOS）的本地 + 云端大模型客户端框架
- 协议：MIT

## 1. 目标与非目标

### 目标
1. **统一原生代码库**：以本地 Swift Package（`Packages/LocalAppleKit`）承载核心模型、路由、流式推理、局域网/配对设备协同与共享 UI；各端 App（`Apps/*`）只保留平台原生壳与交互裁剪。
2. **多端分层本地推理**：
   - **macOS / iOS / iPadOS**：主力本机端，支持 Apple `FoundationModels` + `mlx-swift` 后端，以及预留 `llama.cpp`（GGUF）扩展协议。
   - **tvOS**：支持 1B–3B 低比特量化短上下文策略，默认优先发现局域网主机（Ollama / LM Studio / OpenAI 兼容服务）或走云端。
   - **watchOS**：受限于 1–2 GB 内存与 Jetsam，默认通过 `WatchConnectivity` 借配对 iPhone 本地推理，或直连云端；保留超小模型（<1B）实验性开关。
3. **插件化双后端 + 云端统一**：所有后端统一实现 `LLMProvider` 协议，通过 `InferenceRouter` 按 `OnDevice → Companion/LAN → Cloud` 自动路由与降级。
4. **开源工程友好**：使用 `XcodeGen`（`project.yml`）声明五端工程，避免 `.xcodeproj` 合并冲突；配置 GitHub Actions CI。

### 第一阶段非目标（明确留待后续阶段）
- 不在仓库中打包任何模型权重文件。
- 不在本阶段直接强制拉取重型 C++/MLX 远端依赖导致离线或无 Xcode 环境无法编译；先完成完整协议层、Apple `FoundationModels` 条件编译实装、`MLXBackend` 与 `LlamaCppBackend` 插件契约及内存预算策略，并提供清晰的 `mlx-swift` / `llama.cpp` 接入配置说明。
- 不在本阶段自动推送 GitHub，等本地验收通过后再建仓发布。

## 2. 模块划分

```text
Packages/LocalAppleKit/
├── Sources/
│   ├── CoreKit/           # 领域模型、LLMProvider、DeviceProfile、MemoryBudgetPolicy、InferenceRouter、ModelCatalog
│   ├── CloudProviderKit/  # OpenAI 兼容（Responses + Chat Completions）SSE 流式客户端、LAN Ollama/vLLM 适配、KeychainSecretStore
│   ├── LocalEngineKit/    # LocalInferenceBackend、FoundationModelsBackend、MLXBackendAdapter、LlamaCppExtensionSlot、ModelDownloadPlan & Storage
│   ├── CompanionSyncKit/  # WatchRelayTransport（WatchConnectivity 条件编译）、BonjourServiceBrowser（Network.framework）
│   └── SharedUI/          # ChatViewModel、RouteBadge、MessageListView、ModelCatalogView（跨平台 SwiftUI）
└── Tests/
    ├── CoreKitTests/
    ├── CloudProviderKitTests/
    └── LocalEngineKitTests/
```

## 3. 核心契约与数据流

1. **统一推理协议 `LLMProvider`**
   - 标识：`id`、`displayName`、`tier`（`.onDevice` / `.companion` / `.lan` / `.cloud`）、`supportedPlatforms`
   - 能力查询：`availability(for capability: DeviceCapability) async -> ProviderAvailability`
   - 流式生成：`stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceStreamEvent, Error>`
   - 支持显式取消（Structured Concurrency `Task` cancellation），流式事件区分 `.token(String)`、`.reasoning(String)`、`.usage(TokenUsage)`、`.finished(FinishReason)`。

2. **智能路由 `InferenceRouter`**
   - 输入：`InferenceRequest`、`RoutingPolicy`（`.preferLocal` / `.localOnly` / `.preferLAN` / `.cloudOnly` / `.explicit(providerID)`）、当前设备 `DeviceCapability`。
   - 按策略与设备内存预算筛选可用 Provider：
     - `watchOS` 在 `.preferLocal` 下自动优先 `Companion (iPhone)` → `Cloud`（仅当显式开启 `allowExperimentalWatchLocal` 且模型满足超小预算时才允许本机后端）。
     - `tvOS` 在 `.preferLocal` 下按内存与上下文预算评估本机小模型，否则平滑落到 `LAN` → `Cloud`。
     - `iOS` / `iPadOS` / `macOS` 在 `.preferLocal` 下按 `OnDevice` → `LAN` → `Cloud` 路由，并记录路由决策原因（`RoutingDecision`），不在 UI 上静默吞错。

3. **本地内存预算与安全边界 `MemoryBudgetPolicy`**
   - 按平台和可用内存（`ProcessInfo.processInfo.physicalMemory`）计算推荐最大模型参数规模、量化档位、KV Cache 上下文上限与 MLX buffer cache 上限。
   - 收到内存压力信号或应用退后台时触发统一卸载回调（`unloadIfNeeded(reason:)`）。

4. **凭据与同步安全**
   - API Key 通过 `SecretStore` 协议隔离（默认提供 `KeychainSecretStore`，测试使用内存 mock），严禁写入明文配置或日志。
   - 四/五端会话与设置同步预留 SwiftData/CloudKit 边界。

## 4. 五端 SwiftUI App 入口

- `Apps/iOS`：iPhone 用 `NavigationStack` + 底部输入栏 + 路由切换胶囊；iPad 自动切换 `NavigationSplitView` 两栏/三栏。
- `Apps/macOS`：`NavigationSplitView` + 侧边会话栏 + 顶部路由/内存监控 + 快捷键。
- `Apps/tvOS`：面向 Focus Engine 与 Siri Remote 语音输入的卡片式对话视图 + 局域网主机发现入口。
- `Apps/watchOS`：语音优先单屏触发 + 精简流式回复卡片 + 配对 iPhone 本地转发状态标识。

## 5. 验收标准（第一阶段）

1. `cd Packages/LocalAppleKit && swift build && swift test` 在本机 Swift 6.4.2 环境下全部通过，零警告/错误（Swift 6 严格并发安全）。
2. 核心单元测试覆盖：
   - 五端 `InferenceRouter` 路由决策与显式降级/报错（含 watchOS 内存保护、tvOS 局域网回退、`.localOnly` 无可用本地后端时返回明确错误而非静默切云端）。
   - `MemoryBudgetPolicy` 各平台内存与上下文上限计算。
   - `CloudProviderKit` SSE 流式解析（Chat Completions 与 Responses API chunk 解析、错误状态码处理、请求构造与 Bearer 认证头校验）。
   - `LocalEngineKit` 模型存储路径管理、校验与后端注册/内存压力卸载回调。
3. 根目录提供完整的 `README.md`、`CONTRIBUTING.md`、`LICENSE`、`project.yml`（XcodeGen 五端定义）与 `.github/workflows/ci.yml`。
