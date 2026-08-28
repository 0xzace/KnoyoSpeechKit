import Foundation
import AVFAudio
import Testing
@testable import KnoyoSpeechKit

private final class FakeAssetService: SpeechAssetService, @unchecked Sendable {
    var result: Result<AssetPreparationResult, Error>
    var progressValues: [Double] = []

    init(result: Result<AssetPreparationResult, Error>) {
        self.result = result
    }

    func inspect(locale: Locale) async throws -> SpeechModelAvailability {
        try result.get().availability
    }

    func prepare(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> AssetPreparationResult {
        progressValues.append(0)
        progress(0)
        progressValues.append(0.5)
        progress(0.5)
        let value = try result.get()
        progressValues.append(1)
        progress(1)
        return value
    }

    func delete(locale: Locale) async -> Bool { true }

    func modelAssets() async -> [SpeechModelAsset] { [] }

    func release(locale: Locale) async -> Bool { true }
}

private actor FakeMicrophone: MicrophoneInput {
    private var continuation: AsyncThrowingStream<KnoyoSpeechKit.AudioBuffer, Error>.Continuation?
    private(set) var receivedPolicies: [AudioSessionPolicy] = []

    func start(format: AVAudioFormat, policy: AudioSessionPolicy) async throws -> AsyncThrowingStream<KnoyoSpeechKit.AudioBuffer, Error> {
        let (stream, continuation) = AsyncThrowingStream<KnoyoSpeechKit.AudioBuffer, Error>.makeStream()
        self.continuation = continuation
        receivedPolicies.append(policy)
        return stream
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private actor FakePipeline: SpeechAnalysisPipelineProtocol {
    private var continuation: AsyncThrowingStream<SpeechTranscriptionSegment, Error>.Continuation?
    private(set) var finishCount = 0

    var audioFormat: AVAudioFormat? { get async {
        AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
    } }

    func prepare() async throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    }

    func start() async throws -> AsyncThrowingStream<SpeechTranscriptionSegment, Error> {
        let (stream, continuation) = AsyncThrowingStream<SpeechTranscriptionSegment, Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func append(_ buffer: KnoyoSpeechKit.AudioBuffer) async throws {}

    func finish() async throws {
        finishCount += 1
        continuation?.yield(SpeechTranscriptionSegment(text: "done", isFinal: true))
        continuation?.finish()
        continuation = nil
    }

    func cancel() async {
        continuation?.finish()
        continuation = nil
    }

    func emit(_ segment: SpeechTranscriptionSegment) {
        continuation?.yield(segment)
    }
}

private final class EngineRecorder: @unchecked Sendable {
    var value: SpeechTranscriptionEngine?
}

private func makeAvailability(status: SpeechModelAssetStatus = .installed) -> SpeechModelAvailability {
    SpeechModelAvailability(
        requestedLocaleIdentifier: "en-US",
        matchedLocaleIdentifier: "en-US",
        status: status,
        reservedLocaleIdentifiers: ["en-US"],
        maximumReservedLocales: 2
    )
}

private func makeSession(
    assetResult: Result<AssetPreparationResult, Error>,
    pipeline: FakePipeline = FakePipeline()
) -> (SpeechTranscriptionSession, FakeAssetService, FakePipeline) {
    let assets = FakeAssetService(result: assetResult)
    let microphone = FakeMicrophone()
    let session = SpeechTranscriptionSession(
        configuration: SpeechTranscriptionConfiguration(locale: Locale(identifier: "en-US")),
        assetService: assets,
        microphone: microphone,
        pipelineFactory: { _, _ in pipeline }
    )
    return (session, assets, pipeline)
}

struct CoreTests {
    @Test
    func modelAssetUsesLocaleAsStableIdentity() {
        let asset = SpeechModelAsset(localeIdentifier: "zh-CN", isReserved: true)

        #expect(asset.id == "zh-CN")
        #expect(asset.status == .installed)
        #expect(asset.isInstalled)
        #expect(asset.isReserved)
    }

    @Test
    func volatileResultsAreReplacedByAudioRange() {
        var aggregator = TextAggregator()
        aggregator.accept(SpeechTranscriptionSegment(
            text: "hello",
            isFinal: false,
            audioTimeRange: SpeechAudioTimeRange(start: 0, duration: 1)
        ))
        aggregator.accept(SpeechTranscriptionSegment(
            text: "hello world",
            isFinal: false,
            audioTimeRange: SpeechAudioTimeRange(start: 0, duration: 1.5)
        ))

        #expect(aggregator.snapshot().volatileSegments.map(\.text) == ["hello world"])
    }

    @Test
    func finalResultRemovesCoveredVolatileResult() {
        var aggregator = TextAggregator()
        aggregator.accept(SpeechTranscriptionSegment(
            text: "temporary",
            isFinal: false,
            audioTimeRange: SpeechAudioTimeRange(start: 0, duration: 2)
        ))
        aggregator.accept(SpeechTranscriptionSegment(
            text: "final",
            isFinal: true,
            audioTimeRange: SpeechAudioTimeRange(start: 0, duration: 2)
        ))

        #expect(aggregator.snapshot().finalizedText == "final")
        #expect(aggregator.snapshot().volatileSegments.isEmpty)
    }

    @Test
    func missingRangeReplacesVolatileTail() {
        var aggregator = TextAggregator()
        aggregator.accept(SpeechTranscriptionSegment(text: "one", isFinal: false))
        aggregator.accept(SpeechTranscriptionSegment(text: "one two", isFinal: false))

        #expect(aggregator.snapshot().text == "one two")
    }

    @Test
    func snapshotDoesNotDuplicateWhitespace() {
        let snapshot = SpeechTranscriptionSnapshot(
            finalizedSegments: [SpeechTranscriptionSegment(text: "hello ", isFinal: true)],
            volatileSegments: [SpeechTranscriptionSegment(text: "world", isFinal: false)]
        )

        #expect(snapshot.text == "hello world")
    }

    @Test
    func eventModelsAreSendableAndStable() {
        let error = SpeechTranscriptionError.invalidState(operation: "start", state: .idle)
        let event = SpeechTranscriptionEvent.failed(error, snapshot: .init())
        #expect(event == .failed(error, snapshot: .init()))
    }

    @Test
    func sessionCompletesAndFinalizesThroughInjectedDependencies() async throws {
        let locale = Locale(identifier: "en-US")
        let result = AssetPreparationResult(locale: locale, engine: .speechTranscriber, availability: makeAvailability())
        let (session, assets, pipeline) = makeSession(assetResult: .success(result))

        _ = try await session.prepare()
        #expect(await session.currentState() == .ready)
        #expect(assets.progressValues == [0, 0.5, 1])

        try await session.start()
        #expect(await session.currentState() == .listening)
        await pipeline.emit(SpeechTranscriptionSegment(text: "partial", isFinal: false))
        try await session.stop()

        #expect(await session.currentState() == .completed)
        #expect(await session.currentSnapshot().finalizedText == "done")
        #expect(await session.currentSnapshot().volatileSegments.isEmpty)
    }

    @Test
    func sessionUsesEngineSelectedDuringAssetPreparation() async throws {
        let recorder = EngineRecorder()
        let pipeline = FakePipeline()
        let result = AssetPreparationResult(
            locale: Locale(identifier: "en-US"),
            engine: .dictationTranscriber,
            availability: makeAvailability()
        )
        let session = SpeechTranscriptionSession(
            configuration: SpeechTranscriptionConfiguration(locale: Locale(identifier: "en-US")),
            assetService: FakeAssetService(result: .success(result)),
            microphone: FakeMicrophone(),
            pipelineFactory: { _, engine in
                recorder.value = engine
                return pipeline
            }
        )

        _ = try await session.prepare()
        try await session.start()

        #expect(recorder.value == .dictationTranscriber)
        await session.cancel()
    }

    @Test
    func sessionCancellationPreservesOnlyTheFinalPartition() async throws {
        let result = AssetPreparationResult(
            locale: Locale(identifier: "en-US"),
            engine: .speechTranscriber,
            availability: makeAvailability()
        )
        let (session, _, pipeline) = makeSession(assetResult: .success(result))

        _ = try await session.prepare()
        try await session.start()
        await pipeline.emit(SpeechTranscriptionSegment(text: "guess", isFinal: false))
        await session.cancel()

        #expect(await session.currentState() == .cancelled)
        #expect(await session.currentSnapshot().finalizedText == "")
        let snapshot = await session.currentSnapshot()
        #expect(snapshot.volatileSegments.map(\.text) == ["guess"])
    }

    @Test
    func repeatedStopDoesNotFinalizeTwice() async throws {
        let result = AssetPreparationResult(
            locale: Locale(identifier: "en-US"),
            engine: .speechTranscriber,
            availability: makeAvailability()
        )
        let (session, _, pipeline) = makeSession(assetResult: .success(result))

        _ = try await session.prepare()
        try await session.start()
        try await session.stop()
        try await session.stop()

        #expect(await pipeline.finishCount == 1)
        #expect(await session.currentState() == .completed)
    }

    @Test
    func externallyManagedPolicyReachesTheAudioBoundary() async throws {
        let result = AssetPreparationResult(
            locale: Locale(identifier: "en-US"),
            engine: .speechTranscriber,
            availability: makeAvailability()
        )
        let pipeline = FakePipeline()
        let assets = FakeAssetService(result: .success(result))
        let microphone = FakeMicrophone()
        let session = SpeechTranscriptionSession(
            configuration: SpeechTranscriptionConfiguration(
                locale: Locale(identifier: "en-US"),
                audioSessionPolicy: .externallyManaged
            ),
            assetService: assets,
            microphone: microphone,
            pipelineFactory: { _, _ in pipeline }
        )

        _ = try await session.prepare()
        try await session.start()
        _ = try? await session.stop()

        #expect(await microphone.receivedPolicies == [.externallyManaged])
    }

    @Test
    func sessionRejectsIllegalStartAndCanRecoverAfterFailure() async throws {
        let result = AssetPreparationResult(
            locale: Locale(identifier: "en-US"),
            engine: .speechTranscriber,
            availability: makeAvailability()
        )
        let (session, _, _) = makeSession(assetResult: .success(result))

        do {
            try await session.start()
            Issue.record("start should be rejected before prepare")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .invalidState(operation: "start", state: .idle))
        }

        let failedAssets = FakeAssetService(result: .failure(SpeechTranscriptionError.assetInstallationFailed(reason: "offline")))
        let failedSession = SpeechTranscriptionSession(
            configuration: SpeechTranscriptionConfiguration(locale: Locale(identifier: "en-US")),
            assetService: failedAssets,
            microphone: FakeMicrophone(),
            pipelineFactory: { _, _ in FakePipeline() }
        )
        do {
            try await failedSession.prepare()
            Issue.record("prepare should fail")
        } catch {}
        #expect(await failedSession.currentState() == .failed)
        await failedSession.reset()
        #expect(await failedSession.currentState() == .idle)
    }

    @Test
    func localeMatcherUsesCanonicalBCP47Identifiers() {
        let match = LocaleMatcher.equivalentLocale(
            to: Locale(identifier: "en_US"),
            among: [Locale(identifier: "zh-CN"), Locale(identifier: "en-US")]
        )
        #expect(match?.identifier(.bcp47) == "en-US")
        #expect(LocaleMatcher.equivalentLocale(
            to: Locale(identifier: "fr-FR"),
            among: [Locale(identifier: "en-US")]
        ) == nil)
    }
}
