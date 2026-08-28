# KnoyoSpeechKit

`KnoyoSpeechKit` 是一个最低支持 iOS 26.0 的 Swift Package。本仓库根目录就是包入口，基于 Apple 的 `SpeechAnalyzer` 和 `SpeechTranscriber` 提供设备端实时麦克风转写；当 `SpeechTranscriber.isAvailable == false` 时自动使用 `DictationTranscriber` fallback。

当前开发版本：`0.1.0`

## 特性

- 使用 Swift Concurrency 和 `actor` 管理转写会话生命周期。
- 支持运行时 Locale 检查、系统模型资产准备和下载进度。
- 区分临时结果（volatile）与最终结果（final）。
- 支持正常停止最终化、主动取消、错误恢复和显式释放 Locale 预留。
- `SpeechTranscriber` 不可用时使用 `DictationTranscriber`，复用同一套资产、音频和异步结果流程。
- 不依赖 SwiftUI，不引入第三方依赖。

## 安装

在宿主 App 的 `Package.swift` 中添加本仓库依赖：

```swift
dependencies: [
    .package(url: "<repository-url>", from: "0.1.0")
]
```

并将 `KnoyoSpeechKit` Library Product 添加到目标后导入：

```swift
import KnoyoSpeechKit
```

本仓库是一个完整、独立的 Swift Package，包含 `Package.swift`、`Sources/`、`Tests/` 和本 README；它不包含 Demo App，宿主工程只需依赖 `KnoyoSpeechKit` Library Product。

这是 iOS 26 专用包，不能直接使用 macOS 主机上的 `swift build` 或 `swift test` 验证；它们会尝试以 macOS 为目标编译，并因 `AVAudioSession`、`SpeechAnalyzer` 等 iOS API 不可用而失败。请在包含 iOS 26 SDK 的 Xcode 中打开 `Package.swift`，选择 iOS Simulator 或真机运行包测试；也可以在宿主 App 的测试 Target 中验证消费者流程。`Tests/KnoyoSpeechKitTests` 依赖 iOS 26 SDK，不应在 macOS 主机上直接运行 `swift test`。

## 宿主配置

使用实时麦克风前，宿主 App 的 Info.plist 必须声明：

```xml
<key>NSMicrophoneUsageDescription</key>
<string>用于实时语音转文字。</string>
```

包不会代替宿主申请隐私权限，也不会保存录音或转写历史。

## 最小用法

```swift
import KnoyoSpeechKit

let session = SpeechTranscriptionSession(
    configuration: SpeechTranscriptionConfiguration(
        locale: Locale(identifier: "en-US")
    )
)

let eventTask = Task {
    for await event in session.events {
        switch event {
        case let .stateChanged(state):
            print("状态：\(state.rawValue)")
        case let .assetProgress(progress):
            print("模型进度：\(progress.fractionCompleted)")
        case let .transcription(segment, snapshot):
            print(segment.isFinal ? "最终：\(snapshot.finalizedText)" : "临时：\(snapshot.text)")
        case let .completed(snapshot):
            print("完成：\(snapshot.finalizedText)")
        case let .cancelled(snapshot):
            print("已取消，最终文本：\(snapshot.finalizedText)")
        case let .failed(error, _):
            print("失败：\(error.description)")
        }
    }
}

try await session.prepare()
try await session.start()
// 用户说话...
try await session.stop()

eventTask.cancel()
```

## Locale 与模型资产

支持的 Locale 由设备和系统版本决定，应在运行时读取：

```swift
let supportedLocales = await SpeechTranscriptionSession.supportedLocales
let installedLocales = await SpeechTranscriptionSession.installedLocales
```

Locale 按 BCP 47 语义匹配，不支持请求语言时不会静默切换到其他语言。调用 `prepare()` 时，包会检查设备能力、支持 Locale、已安装模型和当前 Locale 预留：

```swift
let availability = try await session.prepare()
print(availability.status)
```

包优先使用 `SpeechTranscriber`；当其不可用，或它不支持请求 Locale 而 `DictationTranscriber` 支持时，包会选择 `DictationTranscriber`。如果两者都不支持请求 Locale，则返回明确的设备或 Locale 错误。当前最低平台为 iOS 26.0，暂不接入旧版 `SFSpeechRecognizer`。

已安装资产会直接复用；缺失资产会通过系统 `AssetInventory` 安装，并通过 `events` 发送递进的 `assetProgress` 事件。可以读取全部模型资产，使用 `status` 区分已下载和未下载，并按 Locale 单独下载：

```swift
let assets = await SpeechTranscriptionSession.modelAssets
for asset in assets {
    print(asset.localeIdentifier, asset.status, asset.isReserved)
}

let downloaded = try await SpeechTranscriptionSession.downloadAsset(
    locale: Locale(identifier: "zh-CN"),
    progress: { progress in
        print("下载进度：\(progress)")
    }
)

let installedAssets = await SpeechTranscriptionSession.installedAssets
let deleted = await SpeechTranscriptionSession.deleteInstalledAsset(
    locale: Locale(identifier: downloaded.localeIdentifier)
)
```

删除操作对应 Apple `AssetInventory.release`，即释放该 Locale 的预留；返回 `true` 表示系统接受请求，不保证本地模型文件会立即消失。会话结束不会自动释放共享模型预留，需要时也可以显式调用：

```swift
let released = await session.releaseReservedLocale()
```

## 会话生命周期

正常流程：

```text
idle → preparingAssets → ready → listening → finalizing → completed
```

- `prepare()`：检查并准备目标 Locale 的模型资产。
- `start()`：请求麦克风权限并开始实时转写。
- `stop()`：停止输入，等待分析结果最终化。
- `cancel()`：立即终止准备、监听或最终化，不把临时文本标记为最终结果。
- `reset()`：从 `completed`、`failed` 或 `cancelled` 回到 `idle`。

同一会话同一时间只处理一条音频输入序列。非法状态转换会抛出 `SpeechTranscriptionError.invalidState`。

## 结果模型

`SpeechTranscriptionSnapshot` 提供两个文本分区：

- `finalizedSegments` / `finalizedText`：已经确定、不会再修改的结果。
- `volatileSegments`：当前可能被修订的临时结果。
- `text`：最终文本与当前临时文本组成的展示文本。

`SpeechTranscriptionSegment` 还包含 `isFinal` 和可选的 `SpeechAudioTimeRange`，用于关联音频时间范围。

## 音频会话策略

默认使用 `.managed`：包负责配置、激活和停用录音音频会话。

如果宿主已经管理通话、播放、混音或蓝牙音频，应使用 `.externallyManaged`：

```swift
let configuration = SpeechTranscriptionConfiguration(
    locale: Locale(identifier: "zh-CN"),
    audioSessionPolicy: .externallyManaged
)
```

该模式下包不会修改宿主 `AVAudioSession` 的配置或激活状态。

## 错误处理

所有可处理错误通过 `SpeechTranscriptionError` 表达，包括：

- 设备或 Locale 不支持。
- 麦克风权限拒绝、受限或缺少用途说明。
- 模型资产安装失败、取消或 Locale 预留达到上限。
- 音频会话、麦克风输入、音频格式和转写失败。
- 非法生命周期操作。

宿主应根据错误类型提供重试、系统设置或其他用户提示，而不应依赖系统错误文案进行判断。

## 隐私与平台限制

- 仅支持 iOS 26.0 及以上系统。
- 使用 Apple 的设备端 Speech 分析能力，并在 `SpeechTranscriber` 不可用时兼容 `DictationTranscriber`；包本身不上传、记录或持久化用户音频和转写文本。
- 网络只用于系统模型资产下载；模型安装后可在离线状态复用。
- 不支持音频文件批量转写、录音保存、历史记录、翻译或摘要。
- 真实模型、麦克风、下载和离线行为必须在支持的 iOS 26 真机上验证。
