//
//  CockpitRecorderController.swift
//  efb-212
//
//  Low-power iPhone "Cockpit Recorder" state machine.
//  Captures 60-second crash-safe 16 kHz mono WAV chunks + 1 Hz GPS track +
//  flight phase markers + lifecycle events into an OpenEFB Capture Bundle v1.
//  Deliberately avoids instantiating MapLibre or live TranscriptionService
//  to minimize in-flight battery and memory footprint.
//

import AVFoundation
import CoreLocation
import Foundation
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

nonisolated enum CockpitRecorderError: LocalizedError, Sendable {
    case audioBufferOverflow

    var errorDescription: String? {
        switch self {
        case .audioBufferOverflow:
            return "Audio buffer queue overflowed because storage could not keep up."
        }
    }
}

// MARK: - Capture Port Protocol (for dependency injection & unit testing)

nonisolated protocol CockpitAudioCapturePort: Sendable {
    var audioLevel: Float { get async }
    var currentInputRoute: AudioInputRouteInfo { get async }
    func setOnBufferAvailable(_ callback: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?) async
    func setOnInterruptionGap(_ callback: (@Sendable (InterruptionGapReason) -> Void)?) async
    func setOnRouteChange(_ callback: (@Sendable (AudioInputRouteInfo) -> Void)?) async
    func requestRecordPermission() async -> Bool
    func probeInputRoute(profile: AudioQualityProfile) async -> AudioInputRouteInfo
    func startStreamingRecording(flightID: UUID, profile: AudioQualityProfile) async throws
    func stopRecording() async -> URL?
}

extension AudioRecorder: CockpitAudioCapturePort {
    func requestRecordPermission() async -> Bool {
        await Self.requestRecordPermission()
    }
}

// MARK: - Saved Bundle Summary

nonisolated struct SavedBundleSummary: Identifiable, Sendable, Equatable {
    var id: String { sessionID }
    let flightID: UUID
    let sessionID: String
    let bundleURL: URL
    let source: BundleSource
    let startedAtUTC: String
    let chunkCount: Int
    let totalBytes: Int64
    let durationSeconds: TimeInterval
    let hasGPS: Bool
    let sealed: Bool
}

// MARK: - Serial Audio Stream Event

private enum AudioStreamEvent: @unchecked Sendable {
    case pcm(AVAudioPCMBuffer)
    case interruption(InterruptionGapReason)
    case routeChange(AudioInputRouteInfo)
}

// MARK: - CockpitRecorderController

@Observable
@MainActor
final class CockpitRecorderController {

    enum RecorderModeState: Equatable, Sendable {
        case idle
        case armed
        case starting
        case recording
        case stopping
        case error(String)

        var isActive: Bool {
            self == .armed || self == .starting || self == .recording
        }
    }

    // MARK: - Published UI State

    private(set) var mode: RecorderModeState = .idle
    private(set) var inputRoute: AudioInputRouteInfo = .unknown
    private(set) var audioLevelDBFS: Float = -160
    private(set) var elapsedTime: TimeInterval = 0
    private(set) var completedChunkCount: Int = 0
    private(set) var batteryPercent: Int = 100
    private(set) var currentSpeedKnots: Double? = nil
    private(set) var hasGPSFix: Bool = false
    private(set) var activeSessionID: String?
    private(set) var lastCompletedBundleURL: URL?
    private(set) var savedBundles: [SavedBundleSummary] = []

    var gpsAutoStartEnabled: Bool = true
    var autoStartSpeedKnots: Double = 15.0
    var chunkDurationSeconds: Int = 60
    var configuredAircraftTail: String = ""

    // MARK: - Dependencies & Internals

    private let audioCapture: any CockpitAudioCapturePort
    private let bundlesRootURL: URL
    private let locationMonitor: CockpitLocationMonitor?
    private let nowProvider: @Sendable () -> Date
    private let batteryLevelProvider: @Sendable () -> Int?
    var meterPollInterval: Duration = .milliseconds(250)
    var audioStreamBufferCapacity: Int = 256

    private var bundleWriter: FlightBundleWriter?
    private var chunkRecorder: ChunkedWAVRecorder?
    private var audioStreamContinuation: AsyncStream<AudioStreamEvent>.Continuation?
    private var audioConsumerTask: Task<Void, Never>?
    private var streamAppendError: Error?
    private var currentOverflowLatch: OSAllocatedUnfairLock<Bool>?
    private var currentConsumerErrorLatch: OSAllocatedUnfairLock<Error?>?
    var audioConsumerGate: (@Sendable () async -> Void)? = nil
    var asyncErrorDeliveryGate: (@Sendable () async -> Void)? = nil
    var onErrorDeliveryCompleted: (@Sendable () -> Void)? = nil
    var stopTaskPreCheckGate: (@Sendable () async -> Void)? = nil
    var onStopTaskCompleted: (@Sendable () -> Void)? = nil
    private var errorStopTask: Task<Void, Never>? = nil

    private var locationContinuation: AsyncStream<(epoch: UInt64, locations: [CLLocation])>.Continuation?
    private let locationEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var locationConsumerTask: Task<Void, Never>?

    private var phaseDetector = FlightPhaseDetector()
    private var activeFlightID: UUID?
    private var recordingStartDate: Date?
    private var timerTask: Task<Void, Never>?
    private var lastBatteryLogDate: Date = .distantPast
    private var lastValidGPSTimestamp: Date? = nil
    private var previousAltitudeSample: (altitudeFeet: Double, timestamp: Date)? = nil
    private var disarmRequestedDuringStart: Bool = false
    private var pendingStartupLocations: [(location: CLLocation, now: Date?)] = []
    private var isReplayingStartupLocations: Bool = false
    private var startupReplayTask: Task<Void, Never>? = nil
    var beforeAppendTrackPointHook: (@Sendable () async -> Void)? = nil
    var onDidEnterRecordingHook: (@Sendable () async -> Void)? = nil
    var onDidHandleLocationUpdateHook: (@Sendable () -> Void)? = nil

    private let logger = Logger(subsystem: "quartermint.efb-212", category: "CockpitRecorderController")

    // MARK: - Init

    nonisolated static func defaultBatteryPercent() -> Int? {
        #if canImport(UIKit)
        MainActor.assumeIsolated {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let level = UIDevice.current.batteryLevel
            return level >= 0 ? Int((level * 100.0).rounded()) : nil
        }
        #else
        return nil
        #endif
    }

    init(
        audioCapture: any CockpitAudioCapturePort = AudioRecorder(),
        bundlesRootURL: URL = FlightBundleReader.defaultBundlesDirectory(),
        enableCoreLocation: Bool = true,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        batteryLevelProvider: @escaping @Sendable () -> Int? = CockpitRecorderController.defaultBatteryPercent
    ) {
        self.audioCapture = audioCapture
        self.bundlesRootURL = bundlesRootURL
        self.locationMonitor = enableCoreLocation ? CockpitLocationMonitor() : nil
        self.nowProvider = nowProvider
        self.batteryLevelProvider = batteryLevelProvider

        ensureLocationConsumer()
    }

    // MARK: - Lifecycle & Route Probing

    func onAppear() async {
        refreshBatteryLevel()
        // Never scan disk or overwrite active recording callbacks when returning to the Recorder tab mid-flight
        guard audioStreamContinuation == nil && (mode == .idle || mode == .armed || isErrorState) else {
            return
        }
        refreshSavedBundles()
        let probed = await audioCapture.probeInputRoute(profile: .standard)
        guard audioStreamContinuation == nil && (mode == .idle || mode == .armed || isErrorState) else {
            return
        }
        inputRoute = probed
        await wireIdleRouteCallback()
    }

    func refreshSavedBundles() {
        savedBundles = Self.scanSavedBundles(at: bundlesRootURL)
    }

    func refreshSavedBundlesAsync() async {
        let root = bundlesRootURL
        let scanned = await Task.detached(priority: .utility) {
            Self.scanSavedBundles(at: root)
        }.value
        savedBundles = scanned
    }

    private nonisolated static func scanSavedBundles(at root: URL) -> [SavedBundleSummary] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let dirs = try? fm.contentsOfDirectory(
                  at: root,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var summaries: [SavedBundleSummary] = []
        for dir in dirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            if let loaded = try? FlightBundleReader.read(bundleURL: dir, verifyChecksums: false) {
                summaries.append(
                    SavedBundleSummary(
                        flightID: loaded.manifest.flightID,
                        sessionID: loaded.manifest.sessionID,
                        bundleURL: dir,
                        source: loaded.manifest.source,
                        startedAtUTC: loaded.manifest.startedAtUTC,
                        chunkCount: loaded.chunks.count,
                        totalBytes: loaded.totalBytes,
                        durationSeconds: loaded.totalAudioDurationSeconds,
                        hasGPS: loaded.manifest.hasGPS,
                        sealed: loaded.manifest.sealed
                    )
                )
            }
        }
        return summaries.sorted { $0.startedAtUTC > $1.startedAtUTC }
    }

    // MARK: - Arm / Record / Stop

    func arm() async {
        guard mode == .idle || isErrorState else { return }
        locationEpochLock.withLock { $0 &+= 1 }
        mode = .armed
        disarmRequestedDuringStart = false
        pendingStartupLocations.removeAll()
        isReplayingStartupLocations = false
        startupReplayTask = nil
        ensureLocationConsumer()
        locationMonitor?.start()
        let probed = await audioCapture.probeInputRoute(profile: .standard)
        guard audioStreamContinuation == nil && (mode == .idle || mode == .armed || isErrorState) else {
            return
        }
        inputRoute = probed
        await wireIdleRouteCallback()
        refreshBatteryLevel()
        startMeterAndTimerLoop()
        logger.info("Cockpit recorder armed (GPS auto-start: \(self.gpsAutoStartEnabled), threshold: \(self.autoStartSpeedKnots) kt)")
    }

    func disarm() {
        if mode == .starting {
            disarmRequestedDuringStart = true
            locationMonitor?.stop()
            logger.info("Cockpit recorder disarm queued during startup")
            return
        }
        guard mode == .armed else { return }
        locationEpochLock.withLock { $0 &+= 1 }
        timerTask?.cancel()
        timerTask = nil
        locationMonitor?.stop()
        clearLiveGPSDisplay()
        mode = .idle
        logger.info("Cockpit recorder disarmed")
    }

    @discardableResult
    func startRecording(aircraftTail: String? = nil) async -> UUID? {
        guard mode == .idle || mode == .armed || isErrorState else { return nil }

        disarmRequestedDuringStart = false
        pendingStartupLocations.removeAll()
        isReplayingStartupLocations = false
        startupReplayTask = nil
        mode = .starting

        let granted = await audioCapture.requestRecordPermission()
        if disarmRequestedDuringStart {
            await unwindFailedStartup()
            mode = .idle
            return nil
        }
        guard granted else {
            locationMonitor?.stop()
            clearLiveGPSDisplay()
            mode = .error("Microphone permission denied. Enable access in iOS Settings.")
            return nil
        }

        let resolvedTailRaw = aircraftTail ?? configuredAircraftTail
        let trimmedTail = resolvedTailRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTail: String? = trimmedTail.isEmpty ? nil : trimmedTail

        do {
            let flightID = UUID()
            let now = nowProvider()
            try FileManager.default.createDirectory(at: bundlesRootURL, withIntermediateDirectories: true)

            let writer = try FlightBundleWriter(
                rootDirectory: bundlesRootURL,
                flightID: flightID,
                source: .iphone,
                startedAt: now,
                timeTrusted: true,
                hasGPS: false,
                aircraftTail: finalTail
            )

            let chunker = try ChunkedWAVRecorder(
                directoryURL: writer.bundleURL,
                chunkDurationSeconds: chunkDurationSeconds
            )
            await chunker.setOnChunkCompleted { [weak self] count, _, _ in
                Task { @MainActor [weak self] in
                    guard self?.activeFlightID == flightID else { return }
                    self?.completedChunkCount = count
                }
            }

            ensureLocationConsumer()
            let overflowLatch = OSAllocatedUnfairLock<Bool>(initialState: false)
            let consumerErrorLatch = OSAllocatedUnfairLock<Error?>(initialState: nil)
            self.bundleWriter = writer
            self.chunkRecorder = chunker
            self.streamAppendError = nil
            self.currentOverflowLatch = overflowLatch
            self.currentConsumerErrorLatch = consumerErrorLatch
            self.phaseDetector = FlightPhaseDetector()
            self.activeFlightID = flightID
            self.recordingStartDate = now
            self.activeSessionID = writer.sessionID
            self.completedChunkCount = 0
            self.elapsedTime = 0
            self.lastBatteryLogDate = now
            self.previousAltitudeSample = nil

            // Single ordered FIFO stream consumed OFF MainActor; never awaits MainActor inside loop
            let (stream, continuation) = AsyncStream<AudioStreamEvent>.makeStream(bufferingPolicy: .bufferingOldest(max(1, audioStreamBufferCapacity)))
            let gate = self.audioConsumerGate
            let consumer = Task.detached(priority: .userInitiated) { [weak self] in
                @Sendable func latchAndNotifyError(_ err: Error) {
                    let first = consumerErrorLatch.withLock { current -> Bool in
                        if current == nil { current = err; return true }
                        return false
                    }
                    if first {
                        Task { @MainActor [weak self] in
                            self?.recordWriteError(err, forFlightID: flightID)
                        }
                    }
                }

                if let gate {
                    await gate()
                }
                for await event in stream {
                    switch event {
                    case .pcm(let buffer):
                        do {
                            try await chunker.appendPCMBuffer(buffer)
                        } catch {
                            latchAndNotifyError(error)
                        }
                    case .interruption(let reason):
                        do {
                            try await chunker.rotateChunkNow()
                            try await writer.appendEvent(
                                type: "interruption_gap",
                                detail: String(describing: reason)
                            )
                        } catch {
                            latchAndNotifyError(error)
                        }
                    case .routeChange(let route):
                        Task { @MainActor [weak self] in
                            guard self?.activeFlightID == flightID else { return }
                            self?.inputRoute = route
                        }
                        do {
                            try await writer.appendEvent(
                                type: "usb_route_change",
                                detail: "port=\(route.portName) type=\(route.portType) external=\(route.isExternal)"
                            )
                        } catch {
                            latchAndNotifyError(error)
                        }
                    }
                }
            }

            self.audioStreamContinuation = continuation
            self.audioConsumerTask = consumer

            await wireActiveAudioCallbacks(continuation: continuation, overflowLatch: overflowLatch, flightID: flightID)
            try await audioCapture.startStreamingRecording(flightID: flightID, profile: .standard)

            if disarmRequestedDuringStart {
                await unwindFailedStartup()
                mode = .idle
                return nil
            }

            let currentRoute = await audioCapture.currentInputRoute
            self.inputRoute = currentRoute

            try await writer.appendEvent(
                type: "recording_started",
                detail: "route=\(currentRoute.portName) external=\(currentRoute.isExternal)",
                at: now
            )
            refreshBatteryLevel()
            try await writer.appendEvent(type: "battery_pct", detail: "\(batteryPercent)", at: now)

            if disarmRequestedDuringStart {
                await unwindFailedStartup()
                mode = .idle
                return nil
            }

            if let startupWriteErr = streamAppendError
                ?? consumerErrorLatch.withLock({ $0 })
                ?? ((overflowLatch.withLock { $0 }) ? CockpitRecorderError.audioBufferOverflow : nil) {
                throw startupWriteErr
            }

            locationMonitor?.start()
            startMeterAndTimerLoop()
            isReplayingStartupLocations = true
            mode = .recording
            logger.info("Cockpit recording started: session=\(writer.sessionID)")

            let replayTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isReplayingStartupLocations = false }
                while !self.pendingStartupLocations.isEmpty,
                      (self.mode == .recording || self.mode == .stopping) {
                    let next = self.pendingStartupLocations.removeFirst()
                    await self.processLocationUpdate(next.location, now: next.now)
                }
            }
            self.startupReplayTask = replayTask
            if let hook = onDidEnterRecordingHook {
                await hook()
            }
            await replayTask.value
            if self.startupReplayTask == replayTask {
                self.startupReplayTask = nil
            }
            return flightID
        } catch {
            logger.error("Failed to start cockpit recording: \(error.localizedDescription)")
            await unwindFailedStartup()
            mode = .error(error.localizedDescription)
            return nil
        }
    }

    func stopRecording() async {
        guard mode == .recording else { return }
        mode = .stopping
        errorStopTask = nil

        let activeTimer = timerTask
        timerTask = nil
        activeTimer?.cancel()
        await activeTimer?.value
        locationMonitor?.stop()

        _ = await audioCapture.stopRecording()
        await audioCapture.setOnBufferAvailable(nil)
        await audioCapture.setOnInterruptionGap(nil)
        await audioCapture.setOnRouteChange(nil)

        // Drain queued location batches before awaiting startup replay & sealing
        await drainLocationConsumer()
        await startupReplayTask?.value
        startupReplayTask = nil
        isReplayingStartupLocations = false

        // Drain all queued PCM buffers, route events, and interruption rotations in FIFO order
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil
        await audioConsumerTask?.value
        audioConsumerTask = nil
        await wireIdleRouteCallback()

        let endDate = nowProvider()
        var finishError: Error?
        if let chunker = chunkRecorder {
            do {
                let receipts = try await chunker.finish(at: endDate)
                completedChunkCount = receipts.count
            } catch {
                finishError = error
                logger.error("Error finishing WAV chunk: \(error.localizedDescription)")
            }
        }

        let didOverflow = currentOverflowLatch?.withLock { $0 } ?? false
        let consumerErr = currentConsumerErrorLatch?.withLock { $0 }
        let priorWriteError = streamAppendError
            ?? consumerErr
            ?? (didOverflow ? CockpitRecorderError.audioBufferOverflow : nil)
            ?? finishError
        var sealError: Error?
        if priorWriteError == nil, let writer = bundleWriter {
            do {
                refreshBatteryLevel()
                try await writer.appendEvent(type: "battery_pct", detail: "\(batteryPercent)", at: endDate)
                try await writer.appendEvent(type: "recording_stopped", detail: "chunks=\(completedChunkCount)", at: endDate)
                try await writer.seal(endedAt: endDate)
                lastCompletedBundleURL = writer.bundleURL
            } catch {
                sealError = error
                logger.error("Error sealing flight bundle: \(error.localizedDescription)")
            }
        }

        bundleWriter = nil
        chunkRecorder = nil
        streamAppendError = nil
        currentOverflowLatch = nil
        currentConsumerErrorLatch = nil
        activeFlightID = nil
        recordingStartDate = nil
        activeSessionID = nil
        audioLevelDBFS = -160
        previousAltitudeSample = nil
        clearLiveGPSDisplay()
        ensureLocationConsumer()
        refreshSavedBundles()

        if let err = priorWriteError ?? sealError {
            mode = .error("Recording stopped with storage error: \(err.localizedDescription)")
        } else {
            mode = .idle
            logger.info("Cockpit recording stopped cleanly")
        }
    }

    // MARK: - Event & Location Handlers

    /// Synchronous enqueue helper for MainActor callers (preserving exact call-order FIFO and arm epoch).
    func enqueueLocationBatch(_ locations: [CLLocation]) {
        guard !locations.isEmpty else { return }
        ensureLocationConsumer()
        let epoch = locationEpochLock.withLock { $0 }
        locationContinuation?.yield((epoch: epoch, locations: locations))
    }

    func handleLocationUpdate(_ location: CLLocation, now: Date? = nil) async {
        defer { onDidHandleLocationUpdateHook?() }
        if mode == .starting || isReplayingStartupLocations {
            pendingStartupLocations.append((location, now))
            return
        }
        await processLocationUpdate(location, now: now)
    }

    private func processLocationUpdate(_ location: CLLocation, now: Date? = nil) async {
        let now = now ?? nowProvider()
        guard mode == .armed || mode == .recording || mode == .stopping else { return }
        let validFix = location.horizontalAccuracy >= 0
        let freshFix = abs(now.timeIntervalSince(location.timestamp)) <= 15.0
        let liveGPS = validFix && freshFix
        let validSpeed = location.speed >= 0
        let knots: Double? = validSpeed ? (location.speed * 1.94384) : nil

        if liveGPS {
            lastValidGPSTimestamp = location.timestamp
            hasGPSFix = true
            currentSpeedKnots = knots
        } else {
            expireStaleGPSIfNeeded(now: now)
            if !validFix || !freshFix {
                hasGPSFix = false
                currentSpeedKnots = nil
                lastValidGPSTimestamp = nil
            }
        }

        var triggeredAutoStartFlightID: UUID? = nil
        if mode == .armed && gpsAutoStartEnabled && validFix && freshFix, let knots, knots >= autoStartSpeedKnots {
            logger.info("GPS speed auto-start triggered at \(knots, format: .fixed(precision: 1)) kt")
            triggeredAutoStartFlightID = await startRecording()
            // Fall through so the triggering GPS fix is also persisted as the first track point
        }

        guard (mode == .recording || mode == .stopping),
              validFix,
              let flightID = activeFlightID,
              let writer = bundleWriter else { return }
        let inSessionWindow = (triggeredAutoStartFlightID == flightID) || (recordingStartDate.map { location.timestamp >= $0 } ?? false)
        guard inSessionWindow else { return }

        let course = location.course >= 0 ? location.course : 0
        let altitudeFeet = location.altitude * 3.28084
        var verticalSpeedFPM = 0.0
        if location.verticalAccuracy >= 0 {
            if let prev = previousAltitudeSample {
                let dt = location.timestamp.timeIntervalSince(prev.timestamp)
                if dt > 0.1 {
                    verticalSpeedFPM = ((altitudeFeet - prev.altitudeFeet) / dt) * 60.0
                    previousAltitudeSample = (altitudeFeet, location.timestamp)
                }
            } else {
                previousAltitudeSample = (altitudeFeet, location.timestamp)
            }
        }
        let trackPoint = TrackPointRecord(
            flightID: flightID,
            timestamp: location.timestamp,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitudeFeet: altitudeFeet,
            groundSpeedKnots: knots ?? 0,
            verticalSpeedFPM: verticalSpeedFPM,
            courseDegrees: course
        )

        do {
            if let hook = beforeAppendTrackPointHook {
                await hook()
            }
            try await writer.appendTrackPoint(trackPoint)

            let previousPhase = phaseDetector.currentPhase
            let updatedPhase = phaseDetector.process(trackPoint)
            if updatedPhase != previousPhase {
                let marker = PhaseMarkerRecord(
                    flightID: flightID,
                    phase: updatedPhase.rawValue,
                    startTimestamp: location.timestamp,
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude
                )
                try await writer.appendPhaseMarker(marker)
            }
        } catch {
            recordWriteError(error)
        }
    }

    // MARK: - Private Helpers

    private var isErrorState: Bool {
        if case .error = mode { return true }
        return false
    }

    private func clearLiveGPSDisplay() {
        hasGPSFix = false
        currentSpeedKnots = nil
        lastValidGPSTimestamp = nil
    }

    func expireStaleGPSIfNeeded(now: Date? = nil) {
        let checkTime = now ?? nowProvider()
        guard let lastTS = lastValidGPSTimestamp else { return }
        if abs(checkTime.timeIntervalSince(lastTS)) > 15.0 {
            hasGPSFix = false
            currentSpeedKnots = nil
            lastValidGPSTimestamp = nil
        }
    }

    private func recordWriteError(_ error: Error, forFlightID expectedFlightID: UUID? = nil) {
        let targetFlightID = expectedFlightID ?? activeFlightID
        if let expectedFlightID, expectedFlightID != activeFlightID {
            return
        }
        if streamAppendError == nil {
            streamAppendError = error
            logger.error("Bundle write error recorded: \(error.localizedDescription)")
            if mode == .recording {
                let preGate = self.stopTaskPreCheckGate
                let onDone = self.onStopTaskCompleted
                errorStopTask?.cancel()
                errorStopTask = Task { @MainActor [weak self] in
                    if let preGate {
                        await preGate()
                    }
                    guard let self else {
                        onDone?()
                        return
                    }
                    if self.activeFlightID == targetFlightID {
                        await self.stopRecording()
                    }
                    onDone?()
                }
            }
        }
    }

    private func ensureLocationConsumer() {
        guard locationConsumerTask == nil else { return }
        let (stream, continuation) = AsyncStream<(epoch: UInt64, locations: [CLLocation])>.makeStream()
        self.locationContinuation = continuation
        self.locationMonitor?.setContinuation(continuation, epochLock: locationEpochLock)
        self.locationConsumerTask = Task { @MainActor [weak self] in
            for await batch in stream {
                guard let self else { break }
                let activeEpoch = self.locationEpochLock.withLock { $0 }
                guard batch.epoch == activeEpoch else { continue }
                for loc in batch.locations {
                    guard self.locationEpochLock.withLock({ $0 }) == batch.epoch else { break }
                    await self.handleLocationUpdate(loc)
                }
            }
        }
    }

    private func drainLocationConsumer() async {
        locationMonitor?.setContinuation(nil)
        locationContinuation?.finish()
        locationContinuation = nil
        await locationConsumerTask?.value
        locationConsumerTask = nil
    }

    private func unwindFailedStartup() async {
        errorStopTask = nil
        let activeTimer = timerTask
        timerTask = nil
        activeTimer?.cancel()
        await activeTimer?.value
        locationMonitor?.stop()
        _ = await audioCapture.stopRecording()
        await audioCapture.setOnBufferAvailable(nil)
        await audioCapture.setOnInterruptionGap(nil)
        await audioCapture.setOnRouteChange(nil)
        // Detach without awaiting locationConsumerTask.value because GPS auto-start
        // invokes startRecording() from inside locationConsumerTask (avoid self-deadlock).
        locationMonitor?.setContinuation(nil)
        locationContinuation?.finish()
        locationContinuation = nil
        locationConsumerTask = nil
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil
        await audioConsumerTask?.value
        audioConsumerTask = nil
        await wireIdleRouteCallback()
        if let chunker = chunkRecorder {
            _ = try? await chunker.finish()
        }
        bundleWriter = nil
        chunkRecorder = nil
        streamAppendError = nil
        currentOverflowLatch = nil
        currentConsumerErrorLatch = nil
        activeFlightID = nil
        activeSessionID = nil
        recordingStartDate = nil
        audioLevelDBFS = -160
        previousAltitudeSample = nil
        clearLiveGPSDisplay()
        disarmRequestedDuringStart = false
        ensureLocationConsumer()
    }

    private func wireIdleRouteCallback() async {
        guard audioStreamContinuation == nil else { return }
        await audioCapture.setOnRouteChange { [weak self] route in
            Task { @MainActor [weak self] in
                self?.inputRoute = route
            }
        }
        // Re-sync route after restoring idle monitoring so any unplug/replug during drain is captured
        inputRoute = await audioCapture.currentInputRoute
    }

    private nonisolated func enqueueAudioEvent(
        _ event: AudioStreamEvent,
        to continuation: AsyncStream<AudioStreamEvent>.Continuation,
        overflowLatch: OSAllocatedUnfairLock<Bool>,
        flightID: UUID,
        asyncErrorGate: (@Sendable () async -> Void)?,
        onDelivered: (@Sendable () -> Void)?
    ) {
        if case .dropped = continuation.yield(event) {
            overflowLatch.withLock { $0 = true }
            Task { @MainActor [weak self] in
                if let asyncErrorGate {
                    await asyncErrorGate()
                }
                self?.recordWriteError(CockpitRecorderError.audioBufferOverflow, forFlightID: flightID)
                onDelivered?()
            }
        }
    }

    private func wireActiveAudioCallbacks(
        continuation: AsyncStream<AudioStreamEvent>.Continuation,
        overflowLatch: OSAllocatedUnfairLock<Bool>,
        flightID: UUID
    ) async {
        let errGate = self.asyncErrorDeliveryGate
        let onErrDelivered = self.onErrorDeliveryCompleted
        await audioCapture.setOnBufferAvailable { [weak self] buffer, _ in
            self?.enqueueAudioEvent(.pcm(buffer), to: continuation, overflowLatch: overflowLatch, flightID: flightID, asyncErrorGate: errGate, onDelivered: onErrDelivered)
        }
        await audioCapture.setOnRouteChange { [weak self] route in
            self?.enqueueAudioEvent(.routeChange(route), to: continuation, overflowLatch: overflowLatch, flightID: flightID, asyncErrorGate: errGate, onDelivered: onErrDelivered)
        }
        await audioCapture.setOnInterruptionGap { [weak self] reason in
            self?.enqueueAudioEvent(.interruption(reason), to: continuation, overflowLatch: overflowLatch, flightID: flightID, asyncErrorGate: errGate, onDelivered: onErrDelivered)
        }
    }

    private func startMeterAndTimerLoop() {
        timerTask?.cancel()
        let interval = meterPollInterval
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { break }
                if self.mode == .armed {
                    self.refreshBatteryLevel()
                    self.expireStaleGPSIfNeeded()
                    continue
                }
                guard self.mode == .recording else { break }
                let now = self.nowProvider()
                if let start = self.recordingStartDate {
                    self.elapsedTime = now.timeIntervalSince(start)
                }
                let level = await self.audioCapture.audioLevel
                guard !Task.isCancelled, self.mode == .recording else { break }
                self.audioLevelDBFS = level
                self.refreshBatteryLevel()
                self.expireStaleGPSIfNeeded(now: now)

                if now.timeIntervalSince(self.lastBatteryLogDate) >= 60,
                   let writer = self.bundleWriter {
                    self.lastBatteryLogDate = now
                    do {
                        try await writer.appendEvent(type: "battery_pct", detail: "\(self.batteryPercent)", at: now)
                    } catch {
                        self.recordWriteError(error)
                    }
                }
            }
        }
    }

    private func refreshBatteryLevel() {
        if let pct = batteryLevelProvider() {
            batteryPercent = pct
        }
    }
}

// MARK: - Lightweight CoreLocation 1 Hz Monitor (No MapLibre dependency)

@MainActor
private final class CockpitLocationMonitor: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let continuationLock = OSAllocatedUnfairLock<(cont: AsyncStream<(epoch: UInt64, locations: [CLLocation])>.Continuation?, epochLock: OSAllocatedUnfairLock<UInt64>?)>(initialState: (nil, nil))

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .otherNavigation
    }

    func setContinuation(
        _ continuation: AsyncStream<(epoch: UInt64, locations: [CLLocation])>.Continuation?,
        epochLock: OSAllocatedUnfairLock<UInt64>? = nil
    ) {
        continuationLock.withLock {
            $0 = (continuation, epochLock)
        }
    }

    func start() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !locations.isEmpty else { return }
        let state = continuationLock.withLock { $0 }
        guard let cont = state.cont else { return }
        let epoch = state.epochLock?.withLock { $0 } ?? 0
        cont.yield((epoch: epoch, locations: locations))
    }
}
