@preconcurrency import AVFAudio
import Foundation
import Speech

protocol SpeechAnalysisPipelineProtocol: Sendable {
    var audioFormat: AVAudioFormat? { get async }
    func prepare() async throws -> AVAudioFormat
    func start() async throws -> AsyncThrowingStream<SpeechTranscriptionSegment, Error>
    func append(_ buffer: AudioBuffer) async throws
    func finish() async throws
    func cancel() async
}

actor SpeechAnalysisPipeline: SpeechAnalysisPipelineProtocol {
    private final class ConversionInput: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        var supplied = false

        init(buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }
    }

    private let module: any SpeechModule
    private let analyzer: SpeechAnalyzer
    private let resultStreamFactory: @Sendable () -> AsyncThrowingStream<SpeechTranscriptionSegment, Error>
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analysisTask: Task<Void, Never>?
    private var resultContinuation: AsyncThrowingStream<SpeechTranscriptionSegment, Error>.Continuation?
    private var resultTask: Task<Void, Never>?
    private(set) var audioFormat: AVAudioFormat?

    init(locale: Locale, engine: SpeechTranscriptionEngine = .speechTranscriber) {
        switch engine {
        case .speechTranscriber:
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
            module = transcriber
            analyzer = SpeechAnalyzer(modules: [transcriber])
            resultStreamFactory = {
                Self.makeResultStream(from: transcriber) { result in result.text }
            }
        case .dictationTranscriber:
            let transcriber = DictationTranscriber(
                locale: locale,
                contentHints: [],
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
            module = transcriber
            analyzer = SpeechAnalyzer(modules: [transcriber])
            resultStreamFactory = {
                Self.makeResultStream(from: transcriber) { result in result.text }
            }
        }
    }

    func prepare() async throws -> AVAudioFormat {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechTranscriptionError.unsupportedAudioFormat
        }
        try await analyzer.prepareToAnalyze(in: format)
        audioFormat = format
        return format
    }

    func start() async throws -> AsyncThrowingStream<SpeechTranscriptionSegment, Error> {
        guard let format = audioFormat else {
            throw SpeechTranscriptionError.unsupportedAudioFormat
        }
        let (inputSequence, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        let (resultStream, resultContinuation) = AsyncThrowingStream<SpeechTranscriptionSegment, Error>.makeStream()
        self.inputContinuation = inputContinuation
        self.resultContinuation = resultContinuation

        let moduleResultStream = resultStreamFactory()
        let resultContinuationCopy = resultContinuation
        resultTask = Task {
            do {
                for try await segment in moduleResultStream {
                    resultContinuationCopy.yield(segment)
                }
                resultContinuationCopy.finish()
            } catch {
                resultContinuationCopy.finish(throwing: error)
            }
        }

        let analyzer = self.analyzer
        analysisTask = Task {
            do {
                try await analyzer.start(inputSequence: inputSequence)
            } catch {
                resultContinuationCopy.finish(throwing: error)
            }
        }
        _ = format
        return resultStream
    }

    private static func makeResultStream<Module: SpeechModule>(
        from module: Module,
        text: @escaping @Sendable (Module.Result) -> AttributedString
    ) -> AsyncThrowingStream<SpeechTranscriptionSegment, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await result in module.results {
                        let range = result.range
                        let timeRange = range.isValid && range.duration.isValid && range.duration.seconds.isFinite
                            ? SpeechAudioTimeRange(start: range.start.seconds, duration: range.duration.seconds)
                            : nil
                        continuation.yield(
                            SpeechTranscriptionSegment(
                                text: String(text(result).characters),
                                isFinal: result.isFinal,
                                audioTimeRange: timeRange
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func append(_ buffer: AudioBuffer) throws {
        guard let format = audioFormat else {
            throw SpeechTranscriptionError.unsupportedAudioFormat
        }
        let converted = try convert(buffer.value, to: format)
        inputContinuation?.yield(AnalyzerInput(buffer: converted))
    }

    func finish() async throws {
        inputContinuation?.finish()
        inputContinuation = nil
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = await analysisTask?.value
        _ = await resultTask?.value
        resultContinuation = nil
    }

    func cancel() async {
        inputContinuation?.finish()
        inputContinuation = nil
        await analyzer.cancelAndFinishNow()
        analysisTask?.cancel()
        resultTask?.cancel()
        resultContinuation?.finish()
        resultContinuation = nil
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let sourceFormat = buffer.format
        if sourceFormat.sampleRate == format.sampleRate,
           sourceFormat.channelCount == format.channelCount {
            return buffer
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw SpeechTranscriptionError.unsupportedAudioFormat
        }
        let ratio = format.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(max(1, ceil(Double(buffer.frameLength) * ratio))) + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw SpeechTranscriptionError.unsupportedAudioFormat
        }
        var conversionError: NSError?
        let input = ConversionInput(buffer: buffer)
        let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
            if input.supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            input.supplied = true
            outStatus.pointee = .haveData
            return input.buffer
        }
        guard status != .error else {
            throw SpeechTranscriptionError.audioInputFailed(
                reason: conversionError?.localizedDescription ?? "音频格式转换失败"
            )
        }
        return converted
    }
}
