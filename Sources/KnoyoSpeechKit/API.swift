import Foundation

/// KnoyoSpeechKit 的首个公开版本。
public enum KnoyoSpeechKitVersion {
    /// 当前语义化版本。
    public static let current = "0.1.0"
}

/// 音频会话由包管理还是由宿主管理。
public enum AudioSessionPolicy: Sendable, Equatable {
    /// 包配置、激活并在结束时停用录音音频会话。
    case managed
    /// 包不修改宿主的 AVAudioSession，只管理自己的麦克风引擎。
    case externallyManaged
}

/// 一次实时转写会话的配置。
public struct SpeechTranscriptionConfiguration: Sendable, Equatable {
    /// 目标转写语言。
    public let locale: Locale
    /// 音频会话所有权策略。
    public let audioSessionPolicy: AudioSessionPolicy

    /// 创建转写配置。
    public init(locale: Locale, audioSessionPolicy: AudioSessionPolicy = .managed) {
        self.locale = locale
        self.audioSessionPolicy = audioSessionPolicy
    }
}

/// 会话生命周期状态。
public enum SpeechTranscriptionSessionState: String, Sendable, Equatable {
    case idle
    case preparingAssets
    case ready
    case listening
    case finalizing
    case completed
    case cancelled
    case failed
}

/// 模型资产的系统状态。
public enum SpeechModelAssetStatus: String, Sendable, Equatable {
    case unsupported
    case supported
    case downloading
    case installed
}

/// 系统当前已下载的语音模型资产。
public struct SpeechModelAsset: Sendable, Equatable, Identifiable {
    /// 资产对应的 BCP 47 Locale 标识。
    public let localeIdentifier: String
    /// 当前资产状态。
    public let status: SpeechModelAssetStatus
    /// 该 Locale 是否仍被当前 App 预留。
    public let isReserved: Bool

    public init(
        localeIdentifier: String,
        status: SpeechModelAssetStatus = .installed,
        isReserved: Bool
    ) {
        self.localeIdentifier = localeIdentifier
        self.status = status
        self.isReserved = isReserved
    }

    public var id: String { localeIdentifier }

    /// 是否已经下载完成。
    public var isInstalled: Bool { status == .installed }
}

/// 资产准备进度。
public struct SpeechAssetPreparationProgress: Sendable, Equatable {
    public let localeIdentifier: String
    public let fractionCompleted: Double

    public init(localeIdentifier: String, fractionCompleted: Double) {
        self.localeIdentifier = localeIdentifier
        self.fractionCompleted = min(max(fractionCompleted, 0), 1)
    }
}

/// 运行时资产诊断信息。
public struct SpeechModelAvailability: Sendable, Equatable {
    public let requestedLocaleIdentifier: String
    public let matchedLocaleIdentifier: String?
    public let status: SpeechModelAssetStatus
    public let reservedLocaleIdentifiers: [String]
    public let maximumReservedLocales: Int

    public init(
        requestedLocaleIdentifier: String,
        matchedLocaleIdentifier: String?,
        status: SpeechModelAssetStatus,
        reservedLocaleIdentifiers: [String],
        maximumReservedLocales: Int
    ) {
        self.requestedLocaleIdentifier = requestedLocaleIdentifier
        self.matchedLocaleIdentifier = matchedLocaleIdentifier
        self.status = status
        self.reservedLocaleIdentifiers = reservedLocaleIdentifiers
        self.maximumReservedLocales = maximumReservedLocales
    }
}

/// 与转写文本关联的音频时间范围，单位为秒。
public struct SpeechAudioTimeRange: Sendable, Equatable {
    public let start: Double
    public let duration: Double

    public init(start: Double, duration: Double) {
        self.start = start
        self.duration = duration
    }

    public var end: Double { start + duration }
}

/// 一段临时或最终转写文本。
public struct SpeechTranscriptionSegment: Sendable, Equatable {
    public let text: String
    public let isFinal: Bool
    public let audioTimeRange: SpeechAudioTimeRange?

    public init(text: String, isFinal: Bool, audioTimeRange: SpeechAudioTimeRange? = nil) {
        self.text = text
        self.isFinal = isFinal
        self.audioTimeRange = audioTimeRange
    }
}

/// 当前会话的最终片段、临时片段和展示文本。
public struct SpeechTranscriptionSnapshot: Sendable, Equatable {
    public let finalizedSegments: [SpeechTranscriptionSegment]
    public let volatileSegments: [SpeechTranscriptionSegment]

    public init(
        finalizedSegments: [SpeechTranscriptionSegment] = [],
        volatileSegments: [SpeechTranscriptionSegment] = []
    ) {
        self.finalizedSegments = finalizedSegments
        self.volatileSegments = volatileSegments
    }

    /// 按结果顺序拼接的当前展示文本。
    public var text: String {
        Self.join(finalizedSegments + volatileSegments)
    }

    /// 只包含已确定结果的文本。
    public var finalizedText: String {
        Self.join(finalizedSegments)
    }

    private static func join(_ segments: [SpeechTranscriptionSegment]) -> String {
        segments.reduce(into: "") { result, segment in
            let value = segment.text
            guard !value.isEmpty else { return }
            guard !result.isEmpty else {
                result = value
                return
            }
            if result.last?.isWhitespace == true || value.first?.isWhitespace == true {
                result += value
            } else {
                result += " " + value
            }
        }
    }
}

/// 会话向宿主发送的有序事件。
public enum SpeechTranscriptionEvent: Sendable, Equatable {
    case stateChanged(SpeechTranscriptionSessionState)
    case assetProgress(SpeechAssetPreparationProgress)
    case transcription(SpeechTranscriptionSegment, snapshot: SpeechTranscriptionSnapshot)
    case completed(SpeechTranscriptionSnapshot)
    case cancelled(SpeechTranscriptionSnapshot)
    case failed(SpeechTranscriptionError, snapshot: SpeechTranscriptionSnapshot)
}

/// 可由宿主处理的稳定错误分类。
public enum SpeechTranscriptionError: Error, Sendable, Equatable, CustomStringConvertible {
    case deviceUnavailable
    case localeUnsupported(requestedIdentifier: String)
    case microphonePermissionDenied
    case microphonePermissionRestricted
    case microphoneUsageDescriptionMissing
    case assetReservationLimit(maximum: Int, reservedLocaleIdentifiers: [String])
    case assetInstallationFailed(reason: String)
    case assetInstallationCancelled
    case audioSessionFailed(reason: String)
    case audioInputFailed(reason: String)
    case unsupportedAudioFormat
    case transcriptionFailed(reason: String)
    case invalidState(operation: String, state: SpeechTranscriptionSessionState)

    public var description: String {
        switch self {
        case .deviceUnavailable: return "当前设备不支持语音转写"
        case let .localeUnsupported(identifier): return "不支持 Locale：\(identifier)"
        case .microphonePermissionDenied: return "麦克风权限被拒绝"
        case .microphonePermissionRestricted: return "麦克风权限受设备策略限制"
        case .microphoneUsageDescriptionMissing: return "宿主缺少 NSMicrophoneUsageDescription"
        case let .assetReservationLimit(maximum, locales):
            return "Locale 资产预留已达到上限 \(maximum)：\(locales.joined(separator: ", "))"
        case let .assetInstallationFailed(reason): return "模型资产安装失败：\(reason)"
        case .assetInstallationCancelled: return "模型资产安装已取消"
        case let .audioSessionFailed(reason): return "音频会话失败：\(reason)"
        case let .audioInputFailed(reason): return "麦克风输入失败：\(reason)"
        case .unsupportedAudioFormat: return "没有可用的兼容音频格式"
        case let .transcriptionFailed(reason): return "转写失败：\(reason)"
        case let .invalidState(operation, state): return "无法在 \(state.rawValue) 状态执行 \(operation)"
        }
    }
}
