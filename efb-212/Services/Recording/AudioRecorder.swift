//
//  AudioRecorder.swift
//  efb-212
//
//  AVAudioEngine-based cockpit audio recorder with dual output:
//  1. AAC file write for archival recording (legacy path)
//  2. PCM buffer streaming to chunked WAV recorder / transcription service
//
//  Handles audio session configuration (.default mode to avoid .voiceChat
//  sample-rate locking and AEC/AGC on cockpit/ATC audio), external USB-C
//  route preference, iOS 26 activation ordering, interruption recovery, and
//  route change resilience.
//

import AVFoundation
import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Input Route Info

/// Describes the active audio input route for cockpit UI status badges.
struct AudioInputRouteInfo: Sendable, Equatable, Codable {
    let portName: String
    let portType: String
    let isExternal: Bool

    var isUSB: Bool {
        portType == AVAudioSession.Port.usbAudio.rawValue
    }

    static let unknown = AudioInputRouteInfo(
        portName: "Built-In Microphone",
        portType: AVAudioSession.Port.builtInMic.rawValue,
        isExternal: false
    )

    static func isExternalPortType(_ portType: String) -> Bool {
        let externalTypes: Set<String> = [
            AVAudioSession.Port.usbAudio.rawValue,
            AVAudioSession.Port.headsetMic.rawValue,
            AVAudioSession.Port.lineIn.rawValue,
            AVAudioSession.Port.bluetoothHFP.rawValue,
            AVAudioSession.Port.bluetoothLE.rawValue,
            AVAudioSession.Port.carAudio.rawValue
        ]
        return externalTypes.contains(portType)
    }

    /// Deterministic priority ranking for input route selection (lower index = higher priority).
    static func routePriority(for portType: String) -> Int {
        switch portType {
        case AVAudioSession.Port.usbAudio.rawValue: return 0
        case AVAudioSession.Port.headsetMic.rawValue: return 1
        case AVAudioSession.Port.lineIn.rawValue: return 2
        case AVAudioSession.Port.bluetoothHFP.rawValue: return 3
        case AVAudioSession.Port.bluetoothLE.rawValue: return 4
        case AVAudioSession.Port.builtInMic.rawValue: return 5
        default: return 6
        }
    }

    /// Select the highest-priority input route from a candidate list.
    static func selectBestCandidate(from candidates: [AudioInputRouteInfo]) -> AudioInputRouteInfo? {
        candidates.min { lhs, rhs in
            routePriority(for: lhs.portType) < routePriority(for: rhs.portType)
        }
    }
}

// MARK: - AudioRecorder Actor

actor AudioRecorder: AudioRecorderProtocol {

    // MARK: - Properties

    private var audioEngine: AVAudioEngine?
    private var outputFile: AVAudioFile?
    private var _isRecording = false
    private var _audioLevel: Float = -160  // dBFS silence floor
    private var _currentInputRoute: AudioInputRouteInfo = .unknown
    private var flightID: UUID?
    private var activeProfile: AudioQualityProfile = .standard
    private var isStreamOnlyMode = false

    /// Callback for streaming PCM buffers to chunked WAV writer / transcription service.
    var onBufferAvailable: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    /// Callback for gap markers on interruptions.
    var onInterruptionGap: (@Sendable (InterruptionGapReason) -> Void)?

    /// Callback when the active input audio route changes (e.g., USB-C dongle plugged/unplugged).
    var onRouteChange: (@Sendable (AudioInputRouteInfo) -> Void)?

    // Notification observers
    private var interruptionObserver: (any NSObjectProtocol)?
    private var routeChangeObserver: (any NSObjectProtocol)?
    private var didBecomeActiveObserver: (any NSObjectProtocol)?
    private var isPausedByInterruption = false

    private let logger = Logger(subsystem: "quartermint.efb-212", category: "AudioRecorder")

    // MARK: - Callback Setters

    /// Set the buffer streaming callback.
    func setOnBufferAvailable(_ callback: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?) {
        onBufferAvailable = callback
    }

    /// Set the interruption gap callback.
    func setOnInterruptionGap(_ callback: (@Sendable (InterruptionGapReason) -> Void)?) {
        onInterruptionGap = callback
    }

    /// Set the route change callback.
    func setOnRouteChange(_ callback: (@Sendable (AudioInputRouteInfo) -> Void)?) {
        onRouteChange = callback
    }

    // MARK: - AudioRecorderProtocol

    var isRecording: Bool { _isRecording }
    var audioLevel: Float { _audioLevel }
    var currentInputRoute: AudioInputRouteInfo { _currentInputRoute }

    // MARK: - Permission

    /// Request microphone permission using the modern iOS 17+/26+ AVAudioApplication API.
    static func requestRecordPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    // MARK: - Route Inspection

    /// Configure audio session briefly (without starting capture) to probe connected USB/wired input routes.
    @discardableResult
    func probeInputRoute(profile: AudioQualityProfile = .standard) -> AudioInputRouteInfo {
        do {
            try configureAudioSession(profile: profile)
        } catch {
            logger.debug("Probe audio session config skipped: \(error.localizedDescription)")
        }
        let info = Self.readCurrentInputRoute(from: AVAudioSession.sharedInstance())
        _currentInputRoute = info
        return info
    }

    // MARK: - Start Recording

    func startRecording(flightID: UUID, profile: AudioQualityProfile, outputURL: URL) async throws {
        try await startCapture(flightID: flightID, profile: profile, legacyAACURL: outputURL)
    }

    /// Start streaming audio buffers without writing a monolithic AAC file (used by ChunkedWAVRecorder).
    func startStreamingRecording(flightID: UUID, profile: AudioQualityProfile = .standard) async throws {
        try await startCapture(flightID: flightID, profile: profile, legacyAACURL: nil)
    }

    private func startCapture(flightID: UUID, profile: AudioQualityProfile, legacyAACURL: URL?) async throws {
        self.flightID = flightID
        self.activeProfile = profile
        self.isStreamOnlyMode = (legacyAACURL == nil)

        if let outputURL = legacyAACURL {
            let recordingDir = outputURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: recordingDir, withIntermediateDirectories: true)
        }

        // Configure audio session for background cockpit recording
        try configureAudioSession(profile: profile)

        // Create audio engine and verify hardware input availability
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        guard recordingFormat.channelCount > 0 else {
            logger.warning("No audio input available (channelCount == 0). Skipping audio recording.")
            throw EFBError.audioSessionFailed(underlying: AudioRecorderError.noAudioInput)
        }

        var file: AVAudioFile?
        if let outputURL = legacyAACURL {
            let outputSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: profile.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: profile.bitRate
            ]
            file = try AVAudioFile(forWriting: outputURL, settings: outputSettings)
            outputFile = file
        } else {
            outputFile = nil
        }

        installInputTap(on: inputNode, format: recordingFormat, file: file)

        engine.prepare()
        try engine.start()
        audioEngine = engine
        _isRecording = true

        let route = Self.readCurrentInputRoute(from: AVAudioSession.sharedInstance())
        _currentInputRoute = route
        onRouteChange?(route)

        registerNotificationObservers()
        logger.info("Audio recording started for flight \(flightID.uuidString) on route \(route.portName)")
    }

    private func installInputTap(on inputNode: AVAudioInputNode, format: AVAudioFormat, file: AVAudioFile?) {
        let bufferCallback = onBufferAvailable
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            if let file {
                do {
                    try file.write(from: buffer)
                } catch {
                    // Recoverable write error; chunked WAV path captures separately
                }
            }

            bufferCallback?(buffer, time)

            guard let channelData = buffer.floatChannelData else { return }
            let channelDataValue = channelData.pointee
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }

            var sum: Float = 0
            for i in 0..<frameLength {
                let sample = channelDataValue[i]
                sum += sample * sample
            }
            let rms = sqrtf(sum / Float(frameLength))
            let dBFS = rms > 0 ? 20 * log10f(rms) : -160

            Task { [weak self] in
                await self?.updateAudioLevel(dBFS)
            }
        }
    }

    // MARK: - Stop Recording

    func stopRecording() async -> URL? {
        guard _isRecording else { return nil }

        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil

        _isRecording = false
        _audioLevel = -160
        isPausedByInterruption = false

        removeNotificationObservers()

        let fileURL = outputFile?.url
        outputFile = nil

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        logger.info("Audio recording stopped")
        return fileURL
    }

    // MARK: - Pause / Resume

    func pauseRecording() async {
        guard _isRecording else { return }
        audioEngine?.stop()
        logger.info("Audio recording paused")
    }

    func resumeRecording() async throws {
        guard _isRecording else { return }

        try configureAudioSession(profile: activeProfile)

        if let engine = audioEngine {
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
        }
        isPausedByInterruption = false
        let route = Self.readCurrentInputRoute(from: AVAudioSession.sharedInstance())
        _currentInputRoute = route
        onRouteChange?(route)
        logger.info("Audio recording resumed on route \(route.portName)")
    }

    // MARK: - Audio Session Configuration

    private func configureAudioSession(profile: AudioQualityProfile) throws {
        let session = AVAudioSession.sharedInstance()

        // Use .default mode, not .voiceChat: voice-processing I/O locks the hardware to
        // its own sample rate, applies AEC/AGC, and degrades aviation radio intelligibility.
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [
                .allowBluetoothHFP,
                .allowBluetoothA2DP,
                .defaultToSpeaker,
                .mixWithOthers
            ]
        )
        try? session.setPreferredSampleRate(profile.sampleRate)
        try? session.setPreferredIOBufferDuration(0.05)  // 50ms buffer

        // Select best external input before activating
        Self.selectBestInput(on: session)

        // Activate BEFORE requesting preferredInputNumberOfChannels (prevents iOS 26 paramErr -50)
        try session.setActive(true)

        if session.maximumInputNumberOfChannels >= 1 {
            try? session.setPreferredInputNumberOfChannels(1)
        }
    }

    /// Prefer external USB/wired intercom adapter inputs over the built-in microphone.
    private static func selectBestInput(on session: AVAudioSession) {
        guard let inputs = session.availableInputs, !inputs.isEmpty else { return }

        let candidates = inputs.map { desc in
            AudioInputRouteInfo(
                portName: desc.portName,
                portType: desc.portType.rawValue,
                isExternal: AudioInputRouteInfo.isExternalPortType(desc.portType.rawValue)
            )
        }
        guard let best = AudioInputRouteInfo.selectBestCandidate(from: candidates),
              let match = inputs.first(where: { $0.portType.rawValue == best.portType && $0.portName == best.portName }) else {
            return
        }
        try? session.setPreferredInput(match)
    }

    private static func readCurrentInputRoute(from session: AVAudioSession) -> AudioInputRouteInfo {
        if let activeInput = session.currentRoute.inputs.first {
            let portType = activeInput.portType.rawValue
            return AudioInputRouteInfo(
                portName: activeInput.portName,
                portType: portType,
                isExternal: AudioInputRouteInfo.isExternalPortType(portType)
            )
        }
        if let preferred = session.preferredInput {
            let portType = preferred.portType.rawValue
            return AudioInputRouteInfo(
                portName: preferred.portName,
                portType: portType,
                isExternal: AudioInputRouteInfo.isExternalPortType(portType)
            )
        }
        return .unknown
    }

    // MARK: - Audio Level Update

    private func updateAudioLevel(_ level: Float) {
        _audioLevel = level
    }

    // MARK: - Notification Observers

    private func registerNotificationObservers() {
        removeNotificationObservers()
        let center = NotificationCenter.default

        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            Task { [weak self] in
                await self?.handleInterruption(notification)
            }
        }

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            Task { [weak self] in
                await self?.handleRouteChange(notification)
            }
        }

        #if canImport(UIKit)
        didBecomeActiveObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.handleDidBecomeActive()
            }
        }
        #endif
    }

    private func removeNotificationObservers() {
        let center = NotificationCenter.default
        if let obs = interruptionObserver {
            center.removeObserver(obs)
            interruptionObserver = nil
        }
        if let obs = routeChangeObserver {
            center.removeObserver(obs)
            routeChangeObserver = nil
        }
        if let obs = didBecomeActiveObserver {
            center.removeObserver(obs)
            didBecomeActiveObserver = nil
        }
    }

    // MARK: - Interruption Handling

    private func handleInterruption(_ notification: Notification) async {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            logger.info("Audio interruption began")
            await pauseRecording()
            isPausedByInterruption = true
            onInterruptionGap?(.phoneCall)

        case .ended:
            logger.info("Audio interruption ended -- attempting automatic resume")
            let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            if options.contains(.shouldResume) || isPausedByInterruption {
                try? await resumeRecording()
                onInterruptionGap?(.other("interruption_resumed"))
            }

        @unknown default:
            break
        }
    }

    // MARK: - Route Change Handling

    private func handleRouteChange(_ notification: Notification) async {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }

        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable, .override, .categoryChange:
            let session = AVAudioSession.sharedInstance()
            Self.selectBestInput(on: session)
            let updatedRoute = Self.readCurrentInputRoute(from: session)
            _currentInputRoute = updatedRoute
            onRouteChange?(updatedRoute)

            if reason == .oldDeviceUnavailable {
                logger.info("Audio route disconnected -- active route now \(updatedRoute.portName)")
                onInterruptionGap?(.headphoneDisconnect)
            } else {
                logger.info("Audio route changed (\(reason.rawValue)) -- active route now \(updatedRoute.portName)")
            }

            if _isRecording, let engine = audioEngine, !engine.isRunning {
                try? await resumeRecording()
            }
        default:
            break
        }
    }

    // MARK: - Did Become Active Fallback

    private func handleDidBecomeActive() async {
        guard isPausedByInterruption else { return }
        logger.info("App became active with paused recording -- attempting resume")
        try? await resumeRecording()
    }
}

// MARK: - AudioRecorder Errors

enum AudioRecorderError: LocalizedError, Sendable {
    case noAudioInput

    var errorDescription: String? {
        switch self {
        case .noAudioInput:
            return "No audio input available. Audio recording requires a microphone."
        }
    }
}
