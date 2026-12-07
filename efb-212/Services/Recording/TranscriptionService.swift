//
//  TranscriptionService.swift
//  efb-212
//
//  Real-time speech transcription using SpeechAnalyzer (iOS 26) as primary
//  engine with SFSpeechRecognizer on-device fallback.
//  Only isFinal transcript segments are stored to GRDB.
//  Volatile results are displayed in UI via callback.
//
//  Design source: SFR CockpitTranscriptionEngine (680 lines), adapted for iOS 26.
//

import Foundation
import AVFoundation
import CoreMedia
import Speech
import os

// MARK: - Audio Buffer Input

/// Audio buffer wrapper for streaming from AudioRecorder to TranscriptionService.
struct AudioBufferInput: Sendable {
    let buffer: AVAudioPCMBuffer
    let time: AVAudioTime
}

/// Raw transcribed segment within a single audio file before vocabulary normalization
/// or flight-timeline offset mapping.
nonisolated struct RawChunkTranscriptSegment: Sendable, Equatable {
    let text: String
    let confidence: Double
    let startOffset: TimeInterval
    let endOffset: TimeInterval
}

/// Bounded FIFO async channel applying backpressure between PCM feeder and recognizer consumer.
nonisolated struct BoundedAsyncChannel<Element: Sendable>: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol {
        private let channel: BoundedAsyncChannel<Element>

        fileprivate init(channel: BoundedAsyncChannel<Element>) {
            self.channel = channel
        }

        func next() async -> Element? {
            await channel.storage.next()
        }
    }

    private actor Storage {
        private let capacity: Int
        private let onProducerBlocked: (@Sendable () -> Void)?
        private var queue: [Element] = []
        private var waitingProducers: [(id: UUID, element: Element, continuation: CheckedContinuation<Bool, Never>)] = []
        private var cancelledProducerIDs: Set<UUID> = []
        private var waitingConsumer: CheckedContinuation<Element?, Never>?
        private var isFinished = false
        private var isAborted = false

        init(capacity: Int, onProducerBlocked: (@Sendable () -> Void)? = nil) {
            self.capacity = Swift.max(1, capacity)
            self.onProducerBlocked = onProducerBlocked
        }

        func enqueue(_ element: Element, id: UUID, continuation: CheckedContinuation<Bool, Never>) {
            if cancelledProducerIDs.remove(id) != nil || isFinished || isAborted {
                continuation.resume(returning: false)
                return
            }
            if let consumer = waitingConsumer {
                waitingConsumer = nil
                consumer.resume(returning: element)
                continuation.resume(returning: true)
                return
            }
            if queue.count < capacity {
                queue.append(element)
                continuation.resume(returning: true)
                return
            }
            waitingProducers.append((id: id, element: element, continuation: continuation))
            onProducerBlocked?()
        }

        func cancelProducer(id: UUID) {
            if let idx = waitingProducers.firstIndex(where: { $0.id == id }) {
                let entry = waitingProducers.remove(at: idx)
                entry.continuation.resume(returning: false)
            } else {
                cancelledProducerIDs.insert(id)
            }
        }

        func next() async -> Element? {
            if isAborted { return nil }
            if !queue.isEmpty {
                let item = queue.removeFirst()
                if !waitingProducers.isEmpty && !isAborted {
                    let producer = waitingProducers.removeFirst()
                    queue.append(producer.element)
                    producer.continuation.resume(returning: true)
                }
                return item
            }
            if !waitingProducers.isEmpty && !isAborted {
                let producer = waitingProducers.removeFirst()
                producer.continuation.resume(returning: true)
                return producer.element
            }
            if isFinished { return nil }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if isAborted || Task.isCancelled {
                        cont.resume(returning: nil)
                        return
                    }
                    if !queue.isEmpty {
                        let item = queue.removeFirst()
                        if !waitingProducers.isEmpty {
                            let producer = waitingProducers.removeFirst()
                            queue.append(producer.element)
                            producer.continuation.resume(returning: true)
                        }
                        cont.resume(returning: item)
                        return
                    }
                    if !waitingProducers.isEmpty {
                        let producer = waitingProducers.removeFirst()
                        producer.continuation.resume(returning: true)
                        cont.resume(returning: producer.element)
                        return
                    }
                    if isFinished {
                        cont.resume(returning: nil)
                        return
                    }
                    waitingConsumer = cont
                }
            } onCancel: {
                Task { await cancelWaitingConsumer() }
            }
        }

        private func cancelWaitingConsumer() {
            if let consumer = waitingConsumer {
                waitingConsumer = nil
                consumer.resume(returning: nil)
            }
        }

        func finish() {
            guard !isFinished && !isAborted else { return }
            isFinished = true
            let producers = waitingProducers
            waitingProducers.removeAll()
            for entry in producers {
                entry.continuation.resume(returning: false)
            }
            if queue.isEmpty, let consumer = waitingConsumer {
                waitingConsumer = nil
                consumer.resume(returning: nil)
            }
        }

        func abort() {
            guard !isAborted else { return }
            isAborted = true
            isFinished = true
            queue.removeAll()
            let producers = waitingProducers
            waitingProducers.removeAll()
            for entry in producers {
                entry.continuation.resume(returning: false)
            }
            if let consumer = waitingConsumer {
                waitingConsumer = nil
                consumer.resume(returning: nil)
            }
        }

        func hasDrainedAfterFinish() -> Bool {
            isFinished && !isAborted && queue.isEmpty && waitingProducers.isEmpty
        }
    }

    private let storage: Storage

    init(capacity: Int = 4, onProducerBlocked: (@Sendable () -> Void)? = nil) {
        self.storage = Storage(capacity: capacity, onProducerBlocked: onProducerBlocked)
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(channel: self)
    }

    @discardableResult
    func send(_ element: Element) async -> Bool {
        if Task.isCancelled { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                Task {
                    await storage.enqueue(element, id: id, continuation: cont)
                }
            }
        } onCancel: {
            Task {
                await storage.cancelProducer(id: id)
            }
        }
    }

    func finish() async {
        await storage.finish()
    }

    func abort() async {
        await storage.abort()
    }

    func hasDrainedAfterFinish() async -> Bool {
        await storage.hasDrainedAfterFinish()
    }
}

nonisolated enum AudioBatchTranscriptionError: Error, LocalizedError, Equatable, Sendable {
    case bufferAllocationFailed(String)
    case converterInitializationFailed(String)
    case audioConversionFailed(String)
    case audioReadFailed(String)
    case incompleteAnalysis(String)
    case missingCommitAuthorization

    var errorDescription: String? {
        switch self {
        case .bufferAllocationFailed(let detail):
            return "Failed to allocate audio buffer: \(detail)"
        case .converterInitializationFailed(let detail):
            return "Failed to initialize audio format converter: \(detail)"
        case .audioConversionFailed(let detail):
            return "Audio format conversion failed: \(detail)"
        case .audioReadFailed(let detail):
            return "Failed to read audio samples: \(detail)"
        case .incompleteAnalysis(let detail):
            return "Speech analyzer stopped before consuming all audio input: \(detail)"
        case .missingCommitAuthorization:
            return "Refused to persist batch transcription without a quarantine commit gate."
        }
    }
}

/// Strategy interface for batch transcribing one audio file on device (or in tests).
nonisolated protocol ChunkAudioTranscriber: Sendable {
    func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment]
}

/// Default on-device batch chunk transcriber using iOS 26 SpeechAnalyzer with SFSpeechRecognizer fallback.
nonisolated struct AppleOnDeviceChunkTranscriber: ChunkAudioTranscriber {
    nonisolated struct TimedRecognitionToken: Sendable, Equatable {
        let text: String
        let startTime: TimeInterval
        let duration: TimeInterval
        let confidence: Double
    }

    static let defaultTurnPauseThreshold: TimeInterval = 0.5

    private let aviationContextualStrings = [
        "november", "niner", "squawk", "atis", "metar", "pirep",
        "runway", "taxiway", "cleared", "roger", "wilco", "unable",
        "approach", "departure", "tower", "ground", "center", "unicom",
        "altitude", "heading", "flight level", "maintain", "descend", "climb",
    ]

    /// Group word-level recognition tokens into speaker/utterance-sized segments at silence gaps.
    static func groupTimedTokensIntoSegments(
        _ tokens: [TimedRecognitionToken],
        fallbackFormattedText: String = "",
        pauseThreshold: TimeInterval = defaultTurnPauseThreshold
    ) -> [RawChunkTranscriptSegment] {
        let cleaned = tokens.compactMap { token -> TimedRecognitionToken? in
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return TimedRecognitionToken(
                text: trimmed,
                startTime: max(0, token.startTime),
                duration: max(0, token.duration),
                confidence: token.confidence
            )
        }

        guard !cleaned.isEmpty else {
            let fallback = fallbackFormattedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fallback.isEmpty else { return [] }
            return [RawChunkTranscriptSegment(text: fallback, confidence: 0.0, startOffset: 0, endOffset: 0)]
        }

        var groups: [[TimedRecognitionToken]] = [[cleaned[0]]]
        for token in cleaned.dropFirst() {
            if let prev = groups[groups.count - 1].last {
                let prevEnd = prev.startTime + prev.duration
                let gap = token.startTime - prevEnd
                let sentenceEnded = prev.text.hasSuffix(".") || prev.text.hasSuffix("?") || prev.text.hasSuffix("!")
                if gap >= pauseThreshold || (sentenceEnded && gap >= 0.35) {
                    groups.append([token])
                } else {
                    groups[groups.count - 1].append(token)
                }
            }
        }

        return groups.map { group in
            let text = group.map(\.text).joined(separator: " ")
            let start = group.first!.startTime
            let last = group.last!
            let end = max(start, last.startTime + last.duration)
            let avgConf = group.map(\.confidence).reduce(0.0, +) / Double(group.count)
            return RawChunkTranscriptSegment(
                text: text,
                confidence: avgConf,
                startOffset: start,
                endOffset: end
            )
        }
    }

    static func convertBuffer(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let sourceRate = max(1.0, buffer.format.sampleRate)
        let ratio = targetFormat.sampleRate / sourceRate
        let outCap = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64)
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
            throw AudioBatchTranscriptionError.bufferAllocationFailed("target capacity \(outCap)")
        }

        var err: NSError?
        var didSupply = false
        let status = converter.convert(to: converted, error: &err) { _, outStatus in
            if didSupply {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupply = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status == .error || err != nil {
            let detail = err?.localizedDescription ?? "AVAudioConverter returned status .error"
            throw AudioBatchTranscriptionError.audioConversionFailed(detail)
        }
        if buffer.frameLength > 0 && converted.frameLength == 0 {
            throw AudioBatchTranscriptionError.audioConversionFailed("Audio converter produced zero frames for non-empty input.")
        }
        return converted
    }

    static func runStreamingAnalysis(
        maxBufferedChunks: Int = 4,
        onProducerBlocked: (@Sendable () -> Void)? = nil,
        feed: @escaping @Sendable (BoundedAsyncChannel<AnalyzerInput>) async throws -> Void,
        analyze: @escaping @Sendable (BoundedAsyncChannel<AnalyzerInput>) async throws -> Void,
        finalize: @escaping @Sendable () async throws -> Void,
        cancelAnalyzer: @escaping @Sendable () async -> Void,
        collect: @escaping @Sendable () async throws -> [RawChunkTranscriptSegment]
    ) async throws -> [RawChunkTranscriptSegment] {
        let channel = BoundedAsyncChannel<AnalyzerInput>(
            capacity: maxBufferedChunks,
            onProducerBlocked: onProducerBlocked
        )
        let collector = Task<[RawChunkTranscriptSegment], Error> {
            try await collect()
        }
        let feeder = Task<Void, Error> {
            do {
                try await feed(channel)
                await channel.finish()
            } catch {
                await channel.abort()
                throw error
            }
        }
        let analyzerTask = Task<Void, Error> {
            try await analyze(channel)
        }

        let cleanupAndCancel = { @Sendable () async in
            feeder.cancel()
            analyzerTask.cancel()
            collector.cancel()
            await channel.abort()
            await cancelAnalyzer()
        }

        return try await withTaskCancellationHandler {
            do {
                try await analyzerTask.value
                try Task.checkCancellation()
                let drained = await channel.hasDrainedAfterFinish()
                if !drained {
                    await channel.abort()
                    try await feeder.value
                    try Task.checkCancellation()
                    throw AudioBatchTranscriptionError.incompleteAnalysis(
                        "Consumer returned before end of audio stream."
                    )
                }
                try await feeder.value
                try Task.checkCancellation()
                try await finalize()
                return try await collector.value
            } catch {
                await cleanupAndCancel()
                _ = await feeder.result
                _ = await analyzerTask.result
                _ = await collector.result
                throw error
            }
        } onCancel: {
            feeder.cancel()
            analyzerTask.cancel()
            collector.cancel()
            Task {
                await channel.abort()
                await cancelAnalyzer()
            }
        }
    }

    func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
        if #available(iOS 26.0, *) {
            let installedLocales = await SpeechTranscriber.installedLocales
            if installedLocales.contains(locale) {
                return try await transcribeWithSpeechAnalyzer(at: audioURL, locale: locale)
            }
        }
        return try await transcribeWithSFSpeechRecognizer(at: audioURL, locale: locale)
    }

    @available(iOS 26.0, *)
    private func transcribeWithSpeechAnalyzer(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let audioFile = try AVAudioFile(forReading: audioURL)
        let sourceFormat = audioFile.processingFormat

        let converter: AVAudioConverter?
        if let targetFormat, targetFormat != sourceFormat {
            guard let created = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                throw AudioBatchTranscriptionError.converterInitializationFailed(
                    "\(sourceFormat.sampleRate)Hz -> \(targetFormat.sampleRate)Hz"
                )
            }
            converter = created
        } else {
            converter = nil
        }

        return try await Self.runStreamingAnalysis(
            maxBufferedChunks: 4,
            feed: { channel in
                let chunkFrames: AVAudioFrameCount = max(1024, AVAudioFrameCount(sourceFormat.sampleRate))
                while audioFile.framePosition < audioFile.length {
                    try Task.checkCancellation()
                    let remaining = audioFile.length - audioFile.framePosition
                    let framesToRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: framesToRead) else {
                        throw AudioBatchTranscriptionError.bufferAllocationFailed("source capacity \(framesToRead)")
                    }
                    try audioFile.read(into: buffer, frameCount: framesToRead)
                    if buffer.frameLength == 0 {
                        throw AudioBatchTranscriptionError.audioReadFailed(
                            "Expected \(framesToRead) frames at position \(audioFile.framePosition) but read 0 frames."
                        )
                    }
                    let inputBuffer: AVAudioPCMBuffer
                    if let converter, let targetFormat {
                        inputBuffer = try Self.convertBuffer(buffer, using: converter, targetFormat: targetFormat)
                    } else {
                        inputBuffer = buffer
                    }
                    let accepted = await channel.send(AnalyzerInput(buffer: inputBuffer))
                    if !accepted {
                        try Task.checkCancellation()
                        break
                    }
                }
            },
            analyze: { stream in
                _ = try await analyzer.analyzeSequence(stream)
            },
            finalize: {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            },
            cancelAnalyzer: {
                await analyzer.cancelAndFinishNow()
            },
            collect: {
                var collected: [RawChunkTranscriptSegment] = []
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    guard result.isFinal else { continue }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let startSec = max(0, result.range.start.seconds)
                    let endSec = max(startSec, result.range.end.seconds)
                    collected.append(
                        RawChunkTranscriptSegment(
                            text: text,
                            confidence: 0.9,
                            startOffset: startSec.isFinite ? startSec : 0,
                            endOffset: endSec.isFinite ? endSec : 0
                        )
                    )
                }
                return collected
            }
        )
    }

    private func transcribeWithSFSpeechRecognizer(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw EFBError.transcriptionUnavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = aviationContextualStrings
        request.addsPunctuation = true

        final class RecognitionBox: @unchecked Sendable {
            let lock = NSLock()
            var task: SFSpeechRecognitionTask?
            var didResume = false
        }
        let box = RecognitionBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = recognizer.recognitionTask(with: request) { result, error in
                    let alreadyResumed = box.lock.withLock { () -> Bool in
                        if box.didResume { return true }
                        if error != nil || (result?.isFinal ?? false) {
                            box.didResume = true
                        }
                        return false
                    }
                    if alreadyResumed { return }

                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let result, result.isFinal else { return }
                    let best = result.bestTranscription
                    let tokens = best.segments.map {
                        TimedRecognitionToken(
                            text: $0.substring,
                            startTime: $0.timestamp,
                            duration: $0.duration,
                            confidence: Double($0.confidence)
                        )
                    }
                    cont.resume(
                        returning: Self.groupTimedTokensIntoSegments(
                            tokens,
                            fallbackFormattedText: best.formattedString
                        )
                    )
                }
                box.lock.withLock {
                    box.task = task
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            box.lock.withLock {
                box.task?.cancel()
            }
        }
    }
}

// MARK: - Transcription Engine Selection

/// Which speech recognition engine is active.
enum TranscriptionEngine: Sendable {
    case speechAnalyzer   // iOS 26 SpeechAnalyzer (primary)
    case sfSpeechRecognizer  // Fallback
}

// MARK: - Transcription Service

actor TranscriptionService: TranscriptionServiceProtocol {

    private let recordingDB: RecordingDatabase
    private let vocabularyProcessor = AviationVocabularyProcessor()
    private var _isTranscribing = false
    private var flightID: UUID?
    private var transcriptionTask: Task<Void, Never>?
    private var activeEngine: TranscriptionEngine?

    // Buffer streaming via AsyncStream
    private var bufferContinuation: AsyncStream<AudioBufferInput>.Continuation?

    // SFSpeechRecognizer fallback components
    private var sfRecognizer: SFSpeechRecognizer?
    private var sfRecognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfRecognitionTask: SFSpeechRecognitionTask?

    /// Callback for UI updates (volatile + final segments).
    var onTranscriptUpdate: (@Sendable (TranscriptDisplayItem) -> Void)?

    /// Provider for current flight phase (set by coordinator).
    var currentPhaseProvider: (@Sendable () async -> FlightPhaseType)?

    /// Aviation contextual strings for SFSpeechRecognizer to improve accuracy.
    private let aviationContextualStrings = [
        "november", "niner", "squawk", "atis", "metar", "pirep",
        "runway", "taxiway", "cleared", "roger", "wilco", "unable",
        "approach", "departure", "tower", "ground", "center", "unicom",
        "altitude", "heading", "flight level", "maintain", "descend", "climb",
    ]

    private let logger = Logger(subsystem: "quartermint.efb-212", category: "TranscriptionService")

    // MARK: - Init

    init(recordingDB: RecordingDatabase) {
        self.recordingDB = recordingDB
    }

    // MARK: - Callback Setters

    /// Set the transcript update callback (called from MapContainerView wiring).
    func setOnTranscriptUpdate(_ callback: (@Sendable (TranscriptDisplayItem) -> Void)?) {
        onTranscriptUpdate = callback
    }

    /// Set the current flight phase provider (called from RecordingCoordinator wiring).
    func setCurrentPhaseProvider(_ provider: (@Sendable () async -> FlightPhaseType)?) {
        currentPhaseProvider = provider
    }

    // MARK: - TranscriptionServiceProtocol

    var isTranscribing: Bool {
        _isTranscribing
    }

    /// Start real-time transcription for a flight.
    /// Checks SpeechAnalyzer availability first, falls back to SFSpeechRecognizer.
    func startTranscription(flightID: UUID) async throws {
        self.flightID = flightID

        // Try SpeechAnalyzer first (iOS 26+)
        let locale = Locale(identifier: "en-US")

        if await checkSpeechAnalyzerAvailability(locale: locale) {
            try await startSpeechAnalyzerTranscription(locale: locale)
            activeEngine = .speechAnalyzer
        } else {
            // Fallback to SFSpeechRecognizer with on-device recognition
            try startSFSpeechRecognizerTranscription(locale: locale)
            activeEngine = .sfSpeechRecognizer
        }

        _isTranscribing = true
        logger.info("Transcription started for flight \(flightID.uuidString) using \(String(describing: self.activeEngine))")
    }

    /// Stop transcription and clean up all resources.
    func stopTranscription() async {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        bufferContinuation?.finish()
        bufferContinuation = nil

        // Clean up SFSpeechRecognizer resources
        sfRecognitionTask?.cancel()
        sfRecognitionTask = nil
        sfRecognitionRequest?.endAudio()
        sfRecognitionRequest = nil
        sfRecognizer = nil

        _isTranscribing = false
        flightID = nil
        activeEngine = nil
        logger.info("Transcription stopped")
    }

    // MARK: - Buffer Feed

    /// Feed audio buffer from AudioRecorder for real-time transcription.
    /// Routes to the active transcription engine.
    func feedBuffer(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        guard _isTranscribing else { return }

        switch activeEngine {
        case .speechAnalyzer:
            // Stream to SpeechAnalyzer via AsyncStream
            bufferContinuation?.yield(AudioBufferInput(buffer: buffer, time: time))

        case .sfSpeechRecognizer:
            // Append to SFSpeechAudioBufferRecognitionRequest
            sfRecognitionRequest?.append(buffer)

        case .none:
            break
        }
    }

    // MARK: - SpeechAnalyzer (iOS 26)

    /// Check if SpeechAnalyzer is available for the given locale.
    private func checkSpeechAnalyzerAvailability(locale: Locale) async -> Bool {
        // SpeechTranscriber.installedLocales contains locales with downloaded models
        if #available(iOS 26.0, *) {
            let installedLocales = await SpeechTranscriber.installedLocales
            return installedLocales.contains(locale)
        }
        return false
    }

    /// Start transcription using SpeechAnalyzer (iOS 26+).
    /// Uses SpeechAnalyzer.process(input:) with an AsyncStream of AnalyzerInput buffers.
    @available(iOS 26.0, *)
    private func startSpeechAnalyzerTranscription(locale: Locale) async throws {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: [.audioTimeRange]
        )

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        )

        // Create buffer stream for feeding audio from AudioRecorder
        let (bufferStream, bufferContinuation) = AsyncStream<AudioBufferInput>.makeStream()
        self.bufferContinuation = bufferContinuation

        // Map AudioBufferInput stream to AnalyzerInput stream
        let inputStream = bufferStream.map { bufferInput -> AnalyzerInput in
            AnalyzerInput(buffer: bufferInput.buffer)
        }

        let recordingDB = self.recordingDB
        let vocabularyProcessor = self.vocabularyProcessor
        let onTranscriptUpdate = self.onTranscriptUpdate
        let currentPhaseProvider = self.currentPhaseProvider
        let flightID = self.flightID!
        let logger = self.logger

        transcriptionTask = Task {
            // Process transcription results in a child task
            let resultsTask = Task {
                do {
                    for try await result in transcriber.results {
                        guard !Task.isCancelled else { break }
                        let text = String(result.text.characters)
                        let processed = vocabularyProcessor.process(text)

                        if result.isFinal {
                            // Get current flight phase
                            let phase = await currentPhaseProvider?() ?? .cruise

                            // Create and store segment to GRDB
                            let segment = TranscriptSegmentRecord(
                                flightID: flightID,
                                text: processed,
                                confidence: 0.9,
                                audioStartTime: 0,
                                audioEndTime: 0,
                                flightPhase: phase.rawValue
                            )

                            do {
                                try recordingDB.insertTranscript(segment)
                            } catch {
                                logger.error("Failed to store transcript: \(error.localizedDescription)")
                            }

                            // Notify UI with final segment
                            let displayItem = TranscriptDisplayItem(
                                id: UUID(),
                                text: processed,
                                timestamp: Date(),
                                isVolatile: false
                            )
                            onTranscriptUpdate?(displayItem)
                        } else {
                            // Volatile result -- UI only, not stored
                            let displayItem = TranscriptDisplayItem(
                                id: UUID(),
                                text: processed,
                                timestamp: Date(),
                                isVolatile: true
                            )
                            onTranscriptUpdate?(displayItem)
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        logger.error("SpeechAnalyzer results error: \(error.localizedDescription)")
                    }
                }
            }

            // Feed audio to analyzer using analyzeSequence(_:)
            do {
                try await analyzer.analyzeSequence(inputStream)
            } catch {
                if !Task.isCancelled {
                    logger.error("SpeechAnalyzer analyze error: \(error.localizedDescription)")
                }
            }

            resultsTask.cancel()
        }
    }

    // MARK: - SFSpeechRecognizer Fallback

    /// Start transcription using SFSpeechRecognizer with on-device recognition.
    private func startSFSpeechRecognizerTranscription(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.isAvailable else {
            throw EFBError.transcriptionUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true  // No time limit
        request.contextualStrings = aviationContextualStrings
        request.addsPunctuation = true

        self.sfRecognizer = recognizer
        self.sfRecognitionRequest = request

        let recordingDB = self.recordingDB
        let vocabularyProcessor = self.vocabularyProcessor
        let onTranscriptUpdate = self.onTranscriptUpdate
        let currentPhaseProvider = self.currentPhaseProvider
        let flightID = self.flightID!
        let logger = self.logger

        sfRecognitionTask = recognizer.recognitionTask(with: request) { result, error in
            if let error = error {
                if (error as NSError).code != 1 {  // Code 1 = cancelled, expected on stop
                    logger.error("SFSpeechRecognizer error: \(error.localizedDescription)")
                }
                return
            }

            guard let result = result else { return }

            let text = result.bestTranscription.formattedString
            let processed = vocabularyProcessor.process(text)

            if result.isFinal {
                // Get confidence from best transcription segments
                let confidence = result.bestTranscription.segments.last?.confidence ?? 0.0

                let segment = TranscriptSegmentRecord(
                    flightID: flightID,
                    text: processed,
                    confidence: Double(confidence),
                    audioStartTime: result.bestTranscription.segments.first?.timestamp ?? 0,
                    audioEndTime: result.bestTranscription.segments.last.map {
                        $0.timestamp + $0.duration
                    } ?? 0,
                    flightPhase: "cruise"  // Will be updated by phase provider
                )

                do {
                    try recordingDB.insertTranscript(segment)
                } catch {
                    logger.error("Failed to store transcript: \(error.localizedDescription)")
                }

                // Notify UI with final segment
                let displayItem = TranscriptDisplayItem(
                    id: UUID(),
                    text: processed,
                    timestamp: Date(),
                    isVolatile: false
                )
                onTranscriptUpdate?(displayItem)
            } else {
                // Volatile result -- UI only
                let displayItem = TranscriptDisplayItem(
                    id: UUID(),
                    text: processed,
                    timestamp: Date(),
                    isVolatile: true
                )
                onTranscriptUpdate?(displayItem)
            }
        }
    }

    // MARK: - Batch Post-Flight Transcription

    private func resolvePhase(at timestamp: Date, in markers: [PhaseMarkerRecord]) -> FlightPhaseType {
        for marker in markers {
            let afterStart = timestamp >= marker.startTimestamp
            let beforeEnd = marker.endTimestamp.map { timestamp <= $0 } ?? true
            if afterStart && beforeEnd, let phase = FlightPhaseType(rawValue: marker.phase) {
                return phase
            }
        }
        return .cruise
    }

    private func buildNormalizedSegments(
        rawSegments: [RawChunkTranscriptSegment],
        flightID: UUID,
        chunkOffsetSeconds: TimeInterval,
        flightStartedAt: Date,
        phaseMarkers: [PhaseMarkerRecord]
    ) -> [TranscriptSegmentRecord] {
        var built: [TranscriptSegmentRecord] = []
        for raw in rawSegments {
            let normalizedText = vocabularyProcessor.process(raw.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedText.isEmpty else { continue }
            let startSec = chunkOffsetSeconds + max(0, raw.startOffset)
            let endSec = max(startSec, chunkOffsetSeconds + max(0, raw.endOffset))
            let ts = flightStartedAt.addingTimeInterval(startSec)
            let phase = resolvePhase(at: ts, in: phaseMarkers)
            built.append(
                TranscriptSegmentRecord(
                    flightID: flightID,
                    timestamp: ts,
                    text: normalizedText,
                    confidence: raw.confidence,
                    audioStartTime: startSec,
                    audioEndTime: endSec,
                    flightPhase: phase.rawValue
                )
            )
        }
        return built
    }

    /// Stage, seal-check, and SHA-256-verify a Capture Bundle v1, then sequentially transcribe all chunks.
    @discardableResult
    func transcribeBundle(
        _ bundle: LoadedFlightBundle,
        phaseMarkers: [PhaseMarkerRecord] = [],
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        persist: Bool = true,
        commitCriticalSection: (@Sendable (UUID, () throws -> Void) throws -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [TranscriptSegmentRecord] {
        try Task.checkCancellation()
        let flightID = bundle.manifest.flightID
        let capturedRevision: Int64?
        if persist {
            guard let commitCriticalSection else {
                throw AudioBatchTranscriptionError.missingCommitAuthorization
            }
            capturedRevision = try recordingDB.transcriptRevision(forFlight: flightID)
            try commitCriticalSection(flightID) {}
        } else {
            capturedRevision = nil
        }
        let staged = try FlightBundleReader.stageVerifiedBundle(bundle)
        defer { staged.cleanup() }
        return try await transcribeVerifiedBundle(
            staged,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber,
            persist: persist,
            expectedTranscriptRevision: capturedRevision,
            commitCriticalSection: commitCriticalSection,
            onProgress: onProgress
        )
    }

    /// Transcribe an already staged and SHA-256-verified Capture Bundle v1.
    @discardableResult
    func transcribeVerifiedBundle(
        _ staged: StagedVerifiedBundle,
        phaseMarkers: [PhaseMarkerRecord] = [],
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        persist: Bool = true,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: (@Sendable (UUID, () throws -> Void) throws -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [TranscriptSegmentRecord] {
        let bundle = staged.bundle
        let transcriber = chunkTranscriber ?? AppleOnDeviceChunkTranscriber()
        let flightID = bundle.manifest.flightID
        let capturedRevision: Int64?
        if persist {
            guard let commitCriticalSection else {
                throw AudioBatchTranscriptionError.missingCommitAuthorization
            }
            if let expectedTranscriptRevision {
                capturedRevision = expectedTranscriptRevision
            } else {
                capturedRevision = try recordingDB.transcriptRevision(forFlight: flightID)
            }
            try commitCriticalSection(flightID) {}
        } else {
            capturedRevision = nil
        }
        let flightStart = BundleFormatting.parseUTC(bundle.manifest.startedAtUTC) ?? Date()
        let resolvedMarkers = phaseMarkers.isEmpty ? bundle.phaseMarkers : phaseMarkers
        let chunks = bundle.chunks.sorted { $0.fileName < $1.fileName }
        let sampleRate = Double(max(1, bundle.audioProtocol.rate))

        var allSegments: [TranscriptSegmentRecord] = []
        var cumulativeOffset: TimeInterval = 0

        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let raw = try await transcriber.transcribeChunk(at: chunk.fileURL, locale: locale)
            let chunkSegments = buildNormalizedSegments(
                rawSegments: raw,
                flightID: flightID,
                chunkOffsetSeconds: cumulativeOffset,
                flightStartedAt: flightStart,
                phaseMarkers: resolvedMarkers
            )
            allSegments.append(contentsOf: chunkSegments)

            let chunkDuration: TimeInterval
            if chunk.frames > 0 {
                chunkDuration = Double(chunk.frames) / sampleRate
            } else if let receipt = chunk.receipt, receipt.frames > 0 {
                chunkDuration = Double(receipt.frames) / sampleRate
            } else {
                chunkDuration = Double(bundle.audioProtocol.chunkS)
            }
            cumulativeOffset += max(0, chunkDuration)
            onProgress?(Double(idx + 1) / Double(max(1, chunks.count)))
        }

        try Task.checkCancellation()
        if persist, let commitCriticalSection {
            try commitCriticalSection(flightID) {
                try Task.checkCancellation()
                try recordingDB.replaceTranscriptSegments(
                    forFlight: flightID,
                    segments: allSegments,
                    expectedTranscriptRevision: capturedRevision
                )
            }
        }
        return allSegments
    }

    /// Batch transcribe a standalone local WAV/M4A file within `trustedAudioRoot` and optionally persist segments to GRDB.
    @discardableResult
    func transcribeAudioFile(
        flightID: UUID,
        audioURL: URL,
        trustedAudioRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        startedAt: Date,
        phaseMarkers: [PhaseMarkerRecord] = [],
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        persist: Bool = true,
        commitCriticalSection: (@Sendable (UUID, () throws -> Void) throws -> Void)? = nil
    ) async throws -> [TranscriptSegmentRecord] {
        try Task.checkCancellation()
        let capturedRevision: Int64?
        if persist {
            guard let commitCriticalSection else {
                throw AudioBatchTranscriptionError.missingCommitAuthorization
            }
            capturedRevision = try recordingDB.transcriptRevision(forFlight: flightID)
            try commitCriticalSection(flightID) {}
        } else {
            capturedRevision = nil
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("openefb-tx-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let ext = audioURL.pathExtension.isEmpty ? "wav" : audioURL.pathExtension
        let stagedAudioURL = try FlightBundleReader.stageRegularFile(
            from: audioURL,
            trustedRoot: trustedAudioRoot,
            into: tempDir,
            fileName: "standalone-source.\(ext)"
        )
        return try await transcribeStagedAudioFile(
            flightID: flightID,
            stagedAudioURL: stagedAudioURL,
            startedAt: startedAt,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber,
            persist: persist,
            expectedTranscriptRevision: capturedRevision,
            commitCriticalSection: commitCriticalSection
        )
    }

    /// Transcribe an audio file already safely staged into a temporary directory by the pipeline or `transcribeAudioFile`.
    @discardableResult
    func transcribeStagedAudioFile(
        flightID: UUID,
        stagedAudioURL: URL,
        startedAt: Date,
        phaseMarkers: [PhaseMarkerRecord] = [],
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        persist: Bool = true,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: (@Sendable (UUID, () throws -> Void) throws -> Void)? = nil
    ) async throws -> [TranscriptSegmentRecord] {
        try Task.checkCancellation()
        let capturedRevision: Int64?
        if persist {
            guard let commitCriticalSection else {
                throw AudioBatchTranscriptionError.missingCommitAuthorization
            }
            if let expectedTranscriptRevision {
                capturedRevision = expectedTranscriptRevision
            } else {
                capturedRevision = try recordingDB.transcriptRevision(forFlight: flightID)
            }
            try commitCriticalSection(flightID) {}
        } else {
            capturedRevision = nil
        }
        let transcriber = chunkTranscriber ?? AppleOnDeviceChunkTranscriber()
        let raw = try await transcriber.transcribeChunk(at: stagedAudioURL, locale: locale)
        try Task.checkCancellation()
        let segments = buildNormalizedSegments(
            rawSegments: raw,
            flightID: flightID,
            chunkOffsetSeconds: 0,
            flightStartedAt: startedAt,
            phaseMarkers: phaseMarkers
        )
        try Task.checkCancellation()
        if persist, let commitCriticalSection {
            try commitCriticalSection(flightID) {
                try Task.checkCancellation()
                try recordingDB.replaceTranscriptSegments(
                    forFlight: flightID,
                    segments: segments,
                    expectedTranscriptRevision: capturedRevision
                )
            }
        }
        return segments
    }
}
