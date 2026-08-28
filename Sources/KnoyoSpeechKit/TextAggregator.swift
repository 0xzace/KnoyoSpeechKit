import Foundation

struct TextAggregator: Sendable {
    private(set) var finalized: [SpeechTranscriptionSegment] = []
    private(set) var volatile: [SpeechTranscriptionSegment] = []

    mutating func accept(_ segment: SpeechTranscriptionSegment) {
        if segment.isFinal {
            if let range = segment.audioTimeRange {
                finalized.removeAll { $0.audioTimeRange.map { Self.overlaps($0, range) } ?? false }
                volatile.removeAll { $0.audioTimeRange.map { Self.overlaps($0, range) } ?? false }
            } else {
                volatile.removeAll()
            }
            finalized.append(segment)
        } else if let range = segment.audioTimeRange {
            volatile.removeAll { $0.audioTimeRange.map { Self.overlaps($0, range) } ?? false }
            volatile.append(segment)
        } else {
            volatile = [segment]
        }
    }

    mutating func reset() {
        finalized.removeAll()
        volatile.removeAll()
    }

    func snapshot() -> SpeechTranscriptionSnapshot {
        SpeechTranscriptionSnapshot(finalizedSegments: finalized, volatileSegments: volatile)
    }

    private static func overlaps(_ lhs: SpeechAudioTimeRange, _ rhs: SpeechAudioTimeRange) -> Bool {
        lhs.start < rhs.end && rhs.start < lhs.end
    }
}
