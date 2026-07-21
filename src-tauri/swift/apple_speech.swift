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

@available(macOS 26.0, *)
private final class AppleSpeechProgressiveStream: @unchecked Sendable {
    struct Snapshot {
        let committed: String
        let tentative: String
        let revision: Int64
        let changed: Bool
        let error: String?
    }

    private let analyzer: SpeechAnalyzer
    private let inputBuilder: AsyncStream<AnalyzerInput>.Continuation
    private let inputFormat: AVAudioFormat
    private let lock = NSLock()
    private var committed = ""
    private var tentative = ""
    private var revision: Int64 = 0
    private var error: String?
    private var resultsTask: Task<Void, Never>?

    init(
        analyzer: SpeechAnalyzer,
        inputBuilder: AsyncStream<AnalyzerInput>.Continuation,
        inputFormat: AVAudioFormat
    ) {
        self.analyzer = analyzer
        self.inputBuilder = inputBuilder
        self.inputFormat = inputFormat
    }

    func collectResults(from transcriber: SpeechTranscriber) {
        resultsTask = Task.detached(priority: .userInitiated) { [self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    lock.withLock {
                        if result.isFinal {
                            committed += text
                            tentative = ""
                        } else {
                            tentative = text
                        }
                        revision += 1
                    }
                }
            } catch {
                record(error)
            }
        }
    }

    func feed(_ samples: UnsafeBufferPointer<Float>) throws {
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let channel = buffer.int16ChannelData?.pointee,
            let source = samples.baseAddress
        else {
            throw NSError(
                domain: "HandyAppleSpeech",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not create Apple Speech audio buffer."]
            )
        }

        for index in 0..<samples.count {
            let normalized = min(max(source[index], -1.0), 1.0)
            channel[index] = Int16(normalized * Float(Int16.max))
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        inputBuilder.yield(AnalyzerInput(buffer: buffer))
    }

    func snapshot(after afterRevision: Int64? = nil) -> Snapshot {
        lock.withLock {
            if let afterRevision, revision == afterRevision, error == nil {
                return Snapshot(
                    committed: "",
                    tentative: "",
                    revision: revision,
                    changed: false,
                    error: nil
                )
            }
            return Snapshot(
                committed: committed,
                tentative: tentative,
                revision: revision,
                changed: true,
                error: error
            )
        }
    }

    func finish() -> Snapshot {
        inputBuilder.finish()
        waitForAnalyzer(cancel: false)
        return snapshot()
    }

    func cancel() {
        inputBuilder.finish()
        waitForAnalyzer(cancel: true)
    }

    private func waitForAnalyzer(cancel: Bool) {
        let semaphore = DispatchSemaphore(value: 0)
        let resultsTask = resultsTask
        Task.detached(priority: .userInitiated) { [self] in
            if cancel {
                await analyzer.cancelAndFinishNow()
            } else {
                do {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                } catch {
                    record(error)
                }
            }
            await resultsTask?.value
            semaphore.signal()
        }
        semaphore.wait()
    }

    private func record(_ newError: Error) {
        lock.withLock {
            if error == nil {
                error = newError.localizedDescription
                revision += 1
            }
        }
    }
}

private final class AppleSpeechStreamStartBox: @unchecked Sendable {
    var stream: UnsafeMutableRawPointer?
    var error: String?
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

            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: SpeechAnalyzer.Options(
                    priority: .userInitiated,
                    modelRetention: .processLifetime
                )
            )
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

@_cdecl("start_apple_speech_stream")
public func startAppleSpeechStream(
    _ localeIdentifier: UnsafePointer<CChar>
) -> UnsafeMutablePointer<AppleSpeechStreamStartResponse> {
    let response = UnsafeMutablePointer<AppleSpeechStreamStartResponse>.allocate(capacity: 1)
    response.initialize(
        to: AppleSpeechStreamStartResponse(stream: nil, success: 0, error_message: nil)
    )

    guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
        response.pointee.error_message = duplicateSpeechCString(
            "Progressive Apple Speech requires macOS 26 and compatible Apple silicon."
        )
        return response
    }

    let requestedLocale = Locale(identifier: String(cString: localeIdentifier))
    let semaphore = DispatchSemaphore(value: 0)
    let box = AppleSpeechStreamStartBox()

    Task.detached(priority: .userInitiated) {
        defer { semaphore.signal() }
        do {
            guard let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: requestedLocale
            ) else {
                throw NSError(
                    domain: "HandyAppleSpeech",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Apple Speech does not support locale \(requestedLocale.identifier)."
                    ]
                )
            }

            let transcriber = SpeechTranscriber(
                locale: locale,
                preset: .progressiveTranscription
            )
            if let installation = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                try await installation.downloadAndInstall()
            }

            guard let inputFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16_000,
                channels: 1,
                interleaved: true
            ) else {
                throw NSError(
                    domain: "HandyAppleSpeech",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Could not create 16 kHz audio format."]
                )
            }

            let (inputSequence, inputBuilder) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: SpeechAnalyzer.Options(
                    priority: .userInitiated,
                    modelRetention: .processLifetime
                )
            )
            try await analyzer.prepareToAnalyze(in: inputFormat)

            let stream = AppleSpeechProgressiveStream(
                analyzer: analyzer,
                inputBuilder: inputBuilder,
                inputFormat: inputFormat
            )
            stream.collectResults(from: transcriber)
            do {
                try await analyzer.start(inputSequence: inputSequence)
            } catch {
                stream.cancel()
                throw error
            }
            box.stream = Unmanaged.passRetained(stream).toOpaque()
        } catch {
            box.error = error.localizedDescription
        }
    }

    semaphore.wait()
    if let stream = box.stream {
        response.pointee.stream = stream
        response.pointee.success = 1
    } else {
        response.pointee.error_message = duplicateSpeechCString(
            box.error ?? "Unknown progressive Apple Speech error"
        )
    }
    return response
}

@_cdecl("feed_apple_speech_stream")
@available(macOS 26.0, *)
public func feedAppleSpeechStream(
    _ streamPointer: UnsafeMutableRawPointer?,
    samples: UnsafePointer<Float>?,
    sampleCount: UInt,
    afterRevision: Int64
) -> UnsafeMutablePointer<AppleSpeechStreamUpdate> {
    guard let streamPointer else {
        return makeStreamUpdate(error: "Apple Speech stream is null.")
    }
    let stream = Unmanaged<AppleSpeechProgressiveStream>
        .fromOpaque(streamPointer)
        .takeUnretainedValue()
    do {
        if let samples, sampleCount > 0 {
            try stream.feed(
                UnsafeBufferPointer(start: samples, count: Int(sampleCount))
            )
        }
        return makeStreamUpdate(snapshot: stream.snapshot(after: afterRevision))
    } catch {
        return makeStreamUpdate(error: error.localizedDescription)
    }
}

@_cdecl("finish_apple_speech_stream")
@available(macOS 26.0, *)
public func finishAppleSpeechStream(
    _ streamPointer: UnsafeMutableRawPointer?
) -> UnsafeMutablePointer<AppleSpeechStreamUpdate> {
    guard let streamPointer else {
        return makeStreamUpdate(error: "Apple Speech stream is null.")
    }
    let unmanaged = Unmanaged<AppleSpeechProgressiveStream>.fromOpaque(streamPointer)
    let stream = unmanaged.takeUnretainedValue()
    let snapshot = stream.finish()
    unmanaged.release()
    return makeStreamUpdate(snapshot: snapshot)
}

@_cdecl("cancel_apple_speech_stream")
@available(macOS 26.0, *)
public func cancelAppleSpeechStream(_ streamPointer: UnsafeMutableRawPointer?) {
    guard let streamPointer else { return }
    let unmanaged = Unmanaged<AppleSpeechProgressiveStream>.fromOpaque(streamPointer)
    unmanaged.takeUnretainedValue().cancel()
    unmanaged.release()
}

@available(macOS 26.0, *)
private func makeStreamUpdate(
    snapshot: AppleSpeechProgressiveStream.Snapshot? = nil,
    error: String? = nil
) -> UnsafeMutablePointer<AppleSpeechStreamUpdate> {
    let response = UnsafeMutablePointer<AppleSpeechStreamUpdate>.allocate(capacity: 1)
    let effectiveError = error ?? snapshot?.error
    response.initialize(
        to: AppleSpeechStreamUpdate(
            committed: effectiveError == nil
                ? duplicateSpeechCString(snapshot?.committed ?? "") : nil,
            tentative: effectiveError == nil
                ? duplicateSpeechCString(snapshot?.tentative ?? "") : nil,
            revision: snapshot?.revision ?? 0,
            changed: snapshot?.changed == true ? 1 : 0,
            success: effectiveError == nil ? 1 : 0,
            error_message: effectiveError.flatMap(duplicateSpeechCString)
        )
    )
    return response
}

@_cdecl("free_apple_speech_stream_start_response")
public func freeAppleSpeechStreamStartResponse(
    _ response: UnsafeMutablePointer<AppleSpeechStreamStartResponse>?
) {
    guard let response else { return }
    if let error = response.pointee.error_message {
        free(UnsafeMutablePointer(mutating: error))
    }
    response.deinitialize(count: 1)
    response.deallocate()
}

@_cdecl("free_apple_speech_stream_update")
public func freeAppleSpeechStreamUpdate(
    _ response: UnsafeMutablePointer<AppleSpeechStreamUpdate>?
) {
    guard let response else { return }
    if let committed = response.pointee.committed {
        free(UnsafeMutablePointer(mutating: committed))
    }
    if let tentative = response.pointee.tentative {
        free(UnsafeMutablePointer(mutating: tentative))
    }
    if let error = response.pointee.error_message {
        free(UnsafeMutablePointer(mutating: error))
    }
    response.deinitialize(count: 1)
    response.deallocate()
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
