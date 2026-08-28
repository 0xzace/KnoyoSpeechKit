import AVFAudio
import Foundation

struct AudioBuffer: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

protocol MicrophoneInput: Sendable {
    func start(format: AVAudioFormat, policy: AudioSessionPolicy) async throws -> AsyncThrowingStream<AudioBuffer, Error>
    func stop() async
}

struct AudioInputInterrupted: Error, Sendable {}

final class SystemMicrophoneInput: MicrophoneInput, @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var continuation: AsyncThrowingStream<AudioBuffer, Error>.Continuation?
    private var observers: [NSObjectProtocol] = []
    private var isRunning = false
    private var activePolicy: AudioSessionPolicy = .managed

    func start(format: AVAudioFormat, policy: AudioSessionPolicy) async throws -> AsyncThrowingStream<AudioBuffer, Error> {
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            throw SpeechTranscriptionError.microphoneUsageDescriptionMissing
        }
        try await requestPermission()
        if policy == .managed {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: [])
                try session.setActive(true)
            } catch {
                throw SpeechTranscriptionError.audioSessionFailed(reason: error.localizedDescription)
            }
        }

        let (stream, continuation) = AsyncThrowingStream<AudioBuffer, Error>.makeStream()
        setStreamState(continuation: continuation, policy: policy)

        let inputNode = engine.inputNode
        guard inputNode.inputFormat(forBus: 0).channelCount > 0 else {
            await stop()
            throw SpeechTranscriptionError.audioInputFailed(reason: "没有可用的麦克风输入通道")
        }
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.yield(buffer)
        }
        installObservers()
        do {
            engine.prepare()
            try engine.start()
        } catch let error as SpeechTranscriptionError {
            await stop()
            throw error
        } catch {
            await stop()
            throw SpeechTranscriptionError.audioInputFailed(reason: error.localizedDescription)
        }
        return stream
    }

    func stop() async {
        let stopped = clearStreamState()
        let wasRunning = stopped.wasRunning
        let currentContinuation = stopped.continuation
        let currentObservers = stopped.observers

        guard wasRunning || currentContinuation != nil else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        currentContinuation?.finish()
        for observer in currentObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if stopped.policy == .managed {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func requestPermission() async throws {
        let permission = AVAudioApplication.shared.recordPermission
        switch permission {
        case .granted:
            return
        case .denied:
            throw SpeechTranscriptionError.microphonePermissionDenied
        case .undetermined:
            let granted = await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
            if !granted {
                throw SpeechTranscriptionError.microphonePermissionDenied
            }
        @unknown default:
            throw SpeechTranscriptionError.microphonePermissionRestricted
        }
    }

    private func yield(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let currentContinuation = continuation
        let running = isRunning
        lock.unlock()
        if running {
            currentContinuation?.yield(AudioBuffer(value: buffer))
        }
    }

    private func installObservers() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  typeValue == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.finish(with: AudioInputInterrupted())
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.finish(with: AudioInputInterrupted())
        }
        lock.lock()
        observers = [interruption, routeChange]
        lock.unlock()
    }

    private func setStreamState(
        continuation: AsyncThrowingStream<AudioBuffer, Error>.Continuation,
        policy: AudioSessionPolicy
    ) {
        lock.lock()
        self.continuation = continuation
        self.isRunning = true
        self.activePolicy = policy
        lock.unlock()
    }

    private func clearStreamState() -> (
        wasRunning: Bool,
        continuation: AsyncThrowingStream<AudioBuffer, Error>.Continuation?,
        observers: [NSObjectProtocol],
        policy: AudioSessionPolicy
    ) {
        lock.lock()
        defer { lock.unlock() }
        let result = (isRunning, continuation, observers, activePolicy)
        isRunning = false
        continuation = nil
        observers.removeAll()
        return result
    }

    private func finish(with error: Error) {
        let stopped = clearStreamState()
        guard stopped.wasRunning || stopped.continuation != nil else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        stopped.continuation?.finish(throwing: error)
        for observer in stopped.observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if stopped.policy == .managed {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
