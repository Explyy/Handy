import AVFoundation
import Dispatch
import Foundation
import Speech

private typealias SpeechResponsePointer = UnsafeMutablePointer<AppleSpeechResponse>

private final class AppleSpeechResultBox: @unchecked Sendable {
    var transcription: String?
    var error: String?
    var available = false
}

private func duplicateSpeechCString(_ text: String) -> UnsafeMutablePointer<CChar>? {
    text.withCString { strdup($0) }
}

@_cdecl("is_apple_speech_available")
public func isAppleSpeechAvailable(_ localeIdentifier: UnsafePointer<CChar>) -> Int32 {
    guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
        return 0
    }

    let requestedLocale = Locale(identifier: String(cString: localeIdentifier))
    let semaphore = DispatchSemaphore(value: 0)
    let box = AppleSpeechResultBox()

    Task.detached(priority: .userInitiated) {
        box.available = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) != nil
        semaphore.signal()
    }
    semaphore.wait()
    return box.available ? 1 : 0
}

@_cdecl("transcribe_audio_file_with_apple")
public func transcribeAudioFileWithApple(
    _ audioPath: UnsafePointer<CChar>,
    localeIdentifier: UnsafePointer<CChar>
) -> UnsafeMutablePointer<AppleSpeechResponse> {
    let response = SpeechResponsePointer.allocate(capacity: 1)
    response.initialize(
        to: AppleSpeechResponse(transcription: nil, success: 0, error_message: nil)
    )

    guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
        response.pointee.error_message = duplicateSpeechCString(
            "Apple Speech requires macOS 26 and compatible Apple silicon."
        )
        return response
    }

    let path = String(cString: audioPath)
    let requestedLocale = Locale(identifier: String(cString: localeIdentifier))
    let semaphore = DispatchSemaphore(value: 0)
    let box = AppleSpeechResultBox()

    Task.detached(priority: .userInitiated) {
        defer { semaphore.signal() }
        do {
            guard let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: requestedLocale
            ) else {
                throw NSError(
                    domain: "HandyAppleSpeech",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Apple Speech does not support locale \(requestedLocale.identifier)."
                    ]
                )
            }

            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            if let installation = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                try await installation.downloadAndInstall()
            }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let audioFile = try AVAudioFile(
                forReading: URL(fileURLWithPath: path)
            )

            async let transcription = transcriber.results.reduce("") { partial, result in
                partial + String(result.text.characters)
            }

            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }

            box.transcription = try await transcription
        } catch {
            box.error = error.localizedDescription
        }
    }

    semaphore.wait()

    if let transcription = box.transcription {
        response.pointee.transcription = duplicateSpeechCString(transcription)
        response.pointee.success = 1
    } else {
        response.pointee.error_message = duplicateSpeechCString(
            box.error ?? "Unknown Apple Speech error"
        )
    }
    return response
}

@_cdecl("free_apple_speech_response")
public func freeAppleSpeechResponse(
    _ response: UnsafeMutablePointer<AppleSpeechResponse>?
) {
    guard let response else { return }
    if let transcription = response.pointee.transcription {
        free(UnsafeMutablePointer(mutating: transcription))
    }
    if let error = response.pointee.error_message {
        free(UnsafeMutablePointer(mutating: error))
    }
    response.deinitialize(count: 1)
    response.deallocate()
}
