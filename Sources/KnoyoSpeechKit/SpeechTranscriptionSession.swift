import AVFAudio
import Foundation
import Speech

/// 面向任意 UI 或后台消费者的实时麦克风转写 actor。
///
/// 所有生命周期操作在 actor 内按调用顺序执行；`events` 是唯一的有序状态、资产、结果和终止事件序列。
public actor SpeechTranscriptionSession {
    /// 会话事件序列。宿主应在一个任务中持续消费该序列。
    public nonisolated let events: AsyncStream<SpeechTranscriptionEvent>

    private let configuration: SpeechTranscriptionConfiguration
    private let assetService: SpeechAssetService
    private let microphone: MicrophoneInput
    private let pipelineFactory: @Sendable (Locale, SpeechTranscriptionEngine) -> any SpeechAnalysisPipelineProtocol
    private let eventContinuation: AsyncStream<SpeechTranscriptionEvent>.Continuation
    private var state: SpeechTranscriptionSessionState = .idle
    private var snapshot = SpeechTranscriptionSnapshot()
    private var aggregator = TextAggregator()
    private var effectiveLocale: Locale?
    private var effectiveEngine: SpeechTranscriptionEngine?
    private var preparationTask: Task<AssetPreparationResult, Error>?
    private var pipeline: (any SpeechAnalysisPipelineProtocol)?
    private var audioTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?

    /// 创建使用系统 Speech、AssetInventory 和麦克风实现的会话。
    public init(configuration: SpeechTranscriptionConfiguration) {
        let (events, continuation) = AsyncStream<SpeechTranscriptionEvent>.makeStream()
        self.events = events
        eventContinuation = continuation
        self.configuration = configuration
        assetService = SystemSpeechAssetService()
        microphone = SystemMicrophoneInput()
        pipelineFactory = { locale, engine in SpeechAnalysisPipeline(locale: locale, engine: engine) }
    }

    init(
        configuration: SpeechTranscriptionConfiguration,
        assetService: SpeechAssetService,
        microphone: MicrophoneInput,
        pipelineFactory: @escaping @Sendable (Locale, SpeechTranscriptionEngine) -> any SpeechAnalysisPipelineProtocol = { locale, engine in
            SpeechAnalysisPipeline(locale: locale, engine: engine)
        }
    ) {
        let (events, continuation) = AsyncStream<SpeechTranscriptionEvent>.makeStream()
        self.events = events
        eventContinuation = continuation
        self.configuration = configuration
        self.assetService = assetService
        self.microphone = microphone
        self.pipelineFactory = pipelineFactory
    }

    /// 当前系统是否具备 SpeechTranscriber 能力。若为 false，准备会尝试使用 DictationTranscriber。
    public static var isAvailable: Bool {
        SpeechTranscriber.isAvailable
    }

    /// 返回系统在运行时支持的 Locale 列表。
    ///
    /// 列表合并 `SpeechTranscriber` 与 `DictationTranscriber` 的支持范围，确保
    /// fallback 模块支持的语言不会因为首选模块可用而从公开列表中消失。
    public static var supportedLocales: [Locale] {
        get async {
            async let speechLocales = SpeechTranscriber.supportedLocales
            async let dictationLocales = DictationTranscriber.supportedLocales
            let (speech, dictation) = await (speechLocales, dictationLocales)
            var localesByIdentifier: [String: Locale] = [:]
            for locale in speech + dictation {
                localesByIdentifier[locale.identifier(.bcp47).lowercased()] = locale
            }
            return localesByIdentifier.values.sorted {
                $0.identifier(.bcp47) < $1.identifier(.bcp47)
            }
        }
    }

    /// 返回系统当前已安装的转写 Locale 列表。
    public static var installedLocales: [Locale] {
        get async {
            let assets = await installedAssets
            return assets.map { Locale(identifier: $0.localeIdentifier) }
        }
    }

    /// 返回系统当前支持的全部语音模型资产，并标记每个 Locale 是否已经下载。
    public static var modelAssets: [SpeechModelAsset] {
        get async {
            await SystemSpeechAssetService().modelAssets()
        }
    }

    /// 返回系统当前已下载的语音模型资产。
    public static var installedAssets: [SpeechModelAsset] {
        get async {
            let assets = await modelAssets
            return assets.filter(\.isInstalled)
        }
    }

    /// 下载指定 Locale 的模型资产，并通过回调报告进度。
    @discardableResult
    public static func downloadAsset(
        locale: Locale,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SpeechModelAsset {
        let service = SystemSpeechAssetService()
        let result = try await service.prepare(locale: locale, progress: progress)
        let reservedLocales = await AssetInventory.reservedLocales
        let localeIdentifier = result.locale.identifier(.bcp47)
        let isReserved = reservedLocales.contains {
            $0.identifier(.bcp47).lowercased() == localeIdentifier.lowercased()
        }
        return SpeechModelAsset(
            localeIdentifier: localeIdentifier,
            status: .installed,
            isReserved: isReserved
        )
    }

    /// 删除指定 Locale 的已下载模型资产。
    ///
    /// Apple Speech API 通过释放 Locale 预留来管理模型回收；返回 `true` 表示系统接受了释放请求，
    /// 不代表文件会在该调用返回时立即从设备存储中消失。
    @discardableResult
    public static func deleteInstalledAsset(locale: Locale) async -> Bool {
        await SystemSpeechAssetService().delete(locale: locale)
    }

    /// 当前会话状态。
    public func currentState() -> SpeechTranscriptionSessionState { state }

    /// 当前最终片段、临时片段和展示文本。
    public func currentSnapshot() -> SpeechTranscriptionSnapshot { snapshot }

    /// 查询目标 Locale 的设备、支持和资产预留诊断。
    public func inspectAssets() async throws -> SpeechModelAvailability {
        try await assetService.inspect(locale: configuration.locale)
    }

    /// 检查并准备目标 Locale 的模型资产。
    @discardableResult
    public func prepare() async throws -> SpeechModelAvailability {
        guard state == .idle || state == .failed || state == .cancelled else {
            throw invalidState(operation: "prepare")
        }
        transition(to: .preparingAssets)
        let task = Task { [assetService, configuration, self] in
            try await assetService.prepare(locale: configuration.locale) { progress in
                Task { await self.publishAssetProgress(progress) }
            }
        }
        preparationTask = task
        do {
            let result = try await task.value
            preparationTask = nil
            guard state == .preparingAssets else {
                throw SpeechTranscriptionError.assetInstallationCancelled
            }
            effectiveLocale = result.locale
            effectiveEngine = result.engine
            transition(to: .ready)
            return result.availability
        } catch {
            preparationTask = nil
            if state == .cancelled {
                throw error
            }
            transition(to: .failed)
            let mapped = map(error)
            publish(.failed(mapped, snapshot: snapshot))
            throw mapped
        }
    }

    /// 释放一个由当前包调用方明确指定的 Locale 预留。
    public func releaseReservedLocale() async -> Bool {
        await assetService.release(locale: effectiveLocale ?? configuration.locale)
    }

    /// 请求麦克风并开始实时转写。
    public func start() async throws {
        guard state == .ready else { throw invalidState(operation: "start") }
        guard let locale = effectiveLocale else {
            throw SpeechTranscriptionError.invalidState(operation: "start", state: state)
        }
        guard let engine = effectiveEngine else {
            throw SpeechTranscriptionError.invalidState(operation: "start", state: state)
        }
        let newPipeline = pipelineFactory(locale, engine)
        do {
            let format = try await newPipeline.prepare()
            let stream = try await microphone.start(format: format, policy: configuration.audioSessionPolicy)
            let resultStream = try await newPipeline.start()
            pipeline = newPipeline
            transition(to: .listening)
            audioTask = Task { [weak self, microphone, newPipeline] in
                do {
                    for try await buffer in stream {
                        try Task.checkCancellation()
                        try await newPipeline.append(buffer)
                    }
                } catch is CancellationError {
                } catch {
                    await self?.handleRuntimeFailure(error)
                }
                await microphone.stop()
            }
            resultTask = Task { [weak self, newPipeline] in
                do {
                    for try await segment in resultStream {
                        await self?.accept(segment)
                    }
                } catch {
                    await self?.handleRuntimeFailure(error)
                }
                _ = newPipeline
            }
        } catch {
            await microphone.stop()
            await newPipeline.cancel()
            let mapped = map(error)
            transition(to: .failed)
            publish(.failed(mapped, snapshot: snapshot))
            throw mapped
        }
    }

    /// 停止接受新的麦克风输入并等待分析器最终化。
    public func stop() async throws {
        switch state {
        case .finalizing, .completed, .failed, .cancelled:
            return
        case .listening:
            break
        default:
            throw invalidState(operation: "stop")
        }
        transition(to: .finalizing)
        await microphone.stop()
        do {
            try await pipeline?.finish()
            _ = await audioTask?.value
            _ = await resultTask?.value
            audioTask = nil
            resultTask = nil
            pipeline = nil
            transition(to: .completed)
            publish(.completed(snapshot))
        } catch {
            await finishAfterFailure(error)
            throw map(error)
        }
    }

    /// 立即取消准备、采集或分析，不将临时文本伪装成最终结果。
    public func cancel() async {
        guard state == .preparingAssets || state == .listening || state == .finalizing else { return }
        preparationTask?.cancel()
        preparationTask = nil
        audioTask?.cancel()
        resultTask?.cancel()
        audioTask = nil
        resultTask = nil
        await microphone.stop()
        await pipeline?.cancel()
        pipeline = nil
        transition(to: .cancelled)
        publish(.cancelled(snapshot))
    }

    /// 清理终止资源并回到可再次准备的 idle 状态。
    public func reset() async {
        guard state == .completed || state == .failed || state == .cancelled else { return }
        await microphone.stop()
        await pipeline?.cancel()
        pipeline = nil
        audioTask?.cancel()
        resultTask?.cancel()
        audioTask = nil
        resultTask = nil
        aggregator.reset()
        snapshot = aggregator.snapshot()
        effectiveLocale = nil
        effectiveEngine = nil
        transition(to: .idle)
    }

    private func publishAssetProgress(_ fraction: Double) {
        guard state == .preparingAssets else { return }
        publish(.assetProgress(SpeechAssetPreparationProgress(
            localeIdentifier: configuration.locale.identifier(.bcp47),
            fractionCompleted: fraction
        )))
    }

    private func accept(_ segment: SpeechTranscriptionSegment) {
        guard state == .listening || state == .finalizing else { return }
        aggregator.accept(segment)
        snapshot = aggregator.snapshot()
        publish(.transcription(segment, snapshot: snapshot))
    }

    private func handleRuntimeFailure(_ error: Error) async {
        guard state == .listening || state == .finalizing else { return }
        await finishAfterFailure(error)
    }

    private func finishAfterFailure(_ error: Error) async {
        audioTask?.cancel()
        resultTask?.cancel()
        audioTask = nil
        resultTask = nil
        await microphone.stop()
        await pipeline?.cancel()
        pipeline = nil
        let mapped = map(error)
        transition(to: .failed)
        publish(.failed(mapped, snapshot: snapshot))
    }

    private func transition(to newState: SpeechTranscriptionSessionState) {
        state = newState
        publish(.stateChanged(newState))
    }

    private func invalidState(operation: String) -> SpeechTranscriptionError {
        .invalidState(operation: operation, state: state)
    }

    private func publish(_ event: SpeechTranscriptionEvent) {
        eventContinuation.yield(event)
    }

    private func map(_ error: Error) -> SpeechTranscriptionError {
        if let error = error as? SpeechTranscriptionError { return error }
        if error is AudioInputInterrupted {
            return .audioInputFailed(reason: "音频会话被中断或输入路由发生变化")
        }
        if error is CancellationError { return .assetInstallationCancelled }
        return .transcriptionFailed(reason: error.localizedDescription)
    }
}
