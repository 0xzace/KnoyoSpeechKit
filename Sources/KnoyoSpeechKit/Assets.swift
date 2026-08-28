import Foundation
import Speech

struct AssetPreparationResult: Sendable {
    let locale: Locale
    let engine: SpeechTranscriptionEngine
    let availability: SpeechModelAvailability
}

enum SpeechTranscriptionEngine: Sendable, Equatable {
    case speechTranscriber
    case dictationTranscriber
}

enum LocaleMatcher {
    static func equivalentLocale(to requested: Locale, among candidates: [Locale]) -> Locale? {
        let requestedIdentifier = requested.identifier(.bcp47).lowercased()
        return candidates.first {
            $0.identifier(.bcp47).lowercased() == requestedIdentifier
        }
    }
}

protocol SpeechAssetService: Sendable {
    func inspect(locale: Locale) async throws -> SpeechModelAvailability
    func prepare(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> AssetPreparationResult
    func modelAssets() async -> [SpeechModelAsset]
    func delete(locale: Locale) async -> Bool
    func release(locale: Locale) async -> Bool
}

final class SystemSpeechAssetService: SpeechAssetService, @unchecked Sendable {
    func inspect(locale: Locale) async throws -> SpeechModelAvailability {
        let selection = try await resolve(locale: locale)
        let module = makeModule(locale: selection.locale, engine: selection.engine)
        let status = await AssetInventory.status(forModules: [module])
        return await availability(
            requested: locale,
            matched: selection.locale,
            status: status
        )
    }

    func prepare(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> AssetPreparationResult {
        let selection = try await resolve(locale: locale)
        let matched = selection.locale

        let module = makeModule(locale: matched, engine: selection.engine)
        let before = await AssetInventory.status(forModules: [module])
        if before == .installed {
            progress(1)
            return AssetPreparationResult(
                locale: matched,
                engine: selection.engine,
                availability: await availability(requested: locale, matched: matched, status: .installed)
            )
        }

        let reserved = await AssetInventory.reservedLocales
        let equivalentReserved = reserved.contains { $0.identifier(.bcp47) == matched.identifier(.bcp47) }
        if !equivalentReserved && reserved.count >= AssetInventory.maximumReservedLocales {
            throw SpeechTranscriptionError.assetReservationLimit(
                maximum: AssetInventory.maximumReservedLocales,
                reservedLocaleIdentifiers: reserved.map { $0.identifier(.bcp47) }
            )
        }
        if !equivalentReserved {
            do {
                guard try await AssetInventory.reserve(locale: matched) else {
                    throw SpeechTranscriptionError.assetInstallationFailed(reason: "系统未接受 Locale 预留")
                }
            } catch let error as SpeechTranscriptionError {
                throw error
            } catch {
                throw SpeechTranscriptionError.assetInstallationFailed(reason: error.localizedDescription)
            }
        }

        progress(0)
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                progress(1)
                return AssetPreparationResult(
                    locale: matched,
                    engine: selection.engine,
                    availability: await availability(requested: locale, matched: matched, status: .installed)
                )
            }
            let systemProgress = request.progress
            let progressTask = Task {
                while !systemProgress.isFinished {
                    progress(systemProgress.fractionCompleted)
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { progressTask.cancel() }
            try await request.downloadAndInstall()
            try Task.checkCancellation()
            progress(1)
            return AssetPreparationResult(
                locale: matched,
                engine: selection.engine,
                availability: await availability(requested: locale, matched: matched, status: .installed)
            )
        } catch is CancellationError {
            throw SpeechTranscriptionError.assetInstallationCancelled
        } catch let error as SpeechTranscriptionError {
            throw error
        } catch {
            throw SpeechTranscriptionError.assetInstallationFailed(reason: error.localizedDescription)
        }
    }

    func modelAssets() async -> [SpeechModelAsset] {
        async let speechSupportedLocales = SpeechTranscriber.supportedLocales
        async let dictationSupportedLocales = DictationTranscriber.supportedLocales
        async let speechLocales = SpeechTranscriber.installedLocales
        async let dictationLocales = DictationTranscriber.installedLocales
        async let reservedLocales = AssetInventory.reservedLocales
        let (speechSupported, dictationSupported, speech, dictation, reserved) = await (
            speechSupportedLocales,
            dictationSupportedLocales,
            speechLocales,
            dictationLocales,
            reservedLocales
        )

        var localesByIdentifier: [String: Locale] = [:]
        for locale in speechSupported + dictationSupported + speech + dictation {
            localesByIdentifier[locale.identifier(.bcp47).lowercased()] = locale
        }

        return localesByIdentifier
            .values
            .sorted { $0.identifier(.bcp47) < $1.identifier(.bcp47) }
            .map { locale in
                let identifier = locale.identifier(.bcp47)
                let isInstalled = (speech + dictation).contains {
                    $0.identifier(.bcp47).lowercased() == identifier.lowercased()
                }
                let isReserved = reserved.contains {
                    $0.identifier(.bcp47).lowercased() == identifier.lowercased()
                }
                return SpeechModelAsset(
                    localeIdentifier: identifier,
                    status: isInstalled ? .installed : .supported,
                    isReserved: isReserved
                )
            }
    }

    func delete(locale: Locale) async -> Bool {
        let reserved = await AssetInventory.reservedLocales
        guard let matched = reserved.first(where: {
            $0.identifier(.bcp47).lowercased() == locale.identifier(.bcp47).lowercased()
        }) else {
            return false
        }
        return await AssetInventory.release(reservedLocale: matched)
    }

    func release(locale: Locale) async -> Bool {
        await delete(locale: locale)
    }

    private func resolve(locale: Locale) async throws -> (locale: Locale, engine: SpeechTranscriptionEngine) {
        if SpeechTranscriber.isAvailable,
           let matched = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return (matched, .speechTranscriber)
        }
        if let matched = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            return (matched, .dictationTranscriber)
        }
        let dictationLocales = await DictationTranscriber.supportedLocales
        if SpeechTranscriber.isAvailable || !dictationLocales.isEmpty {
            throw SpeechTranscriptionError.localeUnsupported(requestedIdentifier: locale.identifier)
        }
        throw SpeechTranscriptionError.deviceUnavailable
    }

    private func makeModule(locale: Locale, engine: SpeechTranscriptionEngine) -> any SpeechModule {
        switch engine {
        case .speechTranscriber:
            SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
        case .dictationTranscriber:
            DictationTranscriber(
                locale: locale,
                contentHints: [],
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
        }
    }

    private func availability(
        requested: Locale,
        matched: Locale,
        status: AssetInventory.Status
    ) async -> SpeechModelAvailability {
        let mapped: SpeechModelAssetStatus = switch status {
        case .unsupported: .unsupported
        case .supported: .supported
        case .downloading: .downloading
        case .installed: .installed
        @unknown default: .unsupported
        }
        return SpeechModelAvailability(
            requestedLocaleIdentifier: requested.identifier(.bcp47),
            matchedLocaleIdentifier: matched.identifier(.bcp47),
            status: mapped,
            reservedLocaleIdentifiers: (await AssetInventory.reservedLocales).map { $0.identifier(.bcp47) },
            maximumReservedLocales: AssetInventory.maximumReservedLocales
        )
    }
}
