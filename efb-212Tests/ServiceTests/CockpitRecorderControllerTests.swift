//
//  CockpitRecorderControllerTests.swift
//  efb-212Tests
//
//  Unit tests for CockpitRecorderController: state transitions, startup failure
//  unwinding, GPS auto-start with fix freshness/tail propagation, real callback
//  wiring for route changes, interruption chunk rotation, and post-resume audio.
//

import AVFoundation
import CoreLocation
import Foundation
import os
import os
import Testing
@testable import efb_212

// MARK: - Single-Lock Async Latch Helper

private final class AsyncLatch: Sendable {
    private let state = OSAllocatedUnfairLock<(signaled: Bool, waiters: [CheckedContinuation<Void, Never>])>(
        initialState: (false, [])
    )

    func signal() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.signaled = true
            let w = s.waiters
            s.waiters.removeAll()
            return w
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadySignaled = state.withLock { s -> Bool in
                if s.signaled { return true }
                s.waiters.append(cont)
                return false
            }
            if alreadySignaled {
                cont.resume()
            }
        }
    }
}

// MARK: - Mock Audio Capture Port

actor MockCockpitAudioCapture: CockpitAudioCapturePort {
    var audioLevel: Float = -24.0
    var currentInputRoute: AudioInputRouteInfo = AudioInputRouteInfo(
        portName: "USB-C Cockpit Adapter",
        portType: AVAudioSession.Port.usbAudio.rawValue,
        isExternal: true
    )

    var permissionGranted: Bool = true
    var shouldThrowOnStart: Bool = false
    var onStartStreamingHook: (@Sendable () async -> Void)? = nil
    var routeOnStop: AudioInputRouteInfo?

    private(set) var startStreamingCallCount = 0
    private(set) var stopCallCount = 0

    var onBufferAvailable: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    var onInterruptionGap: (@Sendable (InterruptionGapReason) -> Void)?
    var onRouteChange: (@Sendable (AudioInputRouteInfo) -> Void)?

    func setPermissionGranted(_ granted: Bool) {
        permissionGranted = granted
    }

    func setShouldThrowOnStart(_ shouldThrow: Bool) {
        shouldThrowOnStart = shouldThrow
    }

    func setOnStartStreamingHook(_ hook: (@Sendable () async -> Void)?) {
        onStartStreamingHook = hook
    }

    func setRouteOnStop(_ route: AudioInputRouteInfo?) {
        routeOnStop = route
    }

    func setOnBufferAvailable(_ callback: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?) {
        onBufferAvailable = callback
    }

    func setOnInterruptionGap(_ callback: (@Sendable (InterruptionGapReason) -> Void)?) {
        onInterruptionGap = callback
    }

    func setOnRouteChange(_ callback: (@Sendable (AudioInputRouteInfo) -> Void)?) {
        onRouteChange = callback
    }

    func requestRecordPermission() async -> Bool {
        permissionGranted
    }

    func probeInputRoute(profile: AudioQualityProfile) async -> AudioInputRouteInfo {
        currentInputRoute
    }

    func startStreamingRecording(flightID: UUID, profile: AudioQualityProfile) async throws {
        startStreamingCallCount += 1
        if shouldThrowOnStart {
            throw AudioRecorderError.noAudioInput
        }
        await onStartStreamingHook?()
    }

    func stopRecording() async -> URL? {
        stopCallCount += 1
        if let routeOnStop {
            currentInputRoute = routeOnStop
        }
        return nil
    }

    func emitSampleBuffer(amplitude: Int16 = 200) {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        if let ptr = buffer.int16ChannelData?.pointee {
            for i in 0..<16_000 { ptr[i] = amplitude }
        }
        onBufferAvailable?(buffer, AVAudioTime(sampleTime: 0, atRate: 16_000))
    }

    func emitRouteChange(_ newRoute: AudioInputRouteInfo) {
        currentInputRoute = newRoute
        onRouteChange?(newRoute)
    }

    func emitInterruption(_ reason: InterruptionGapReason) {
        onInterruptionGap?(reason)
    }
}

// MARK: - Tests

@Suite("CockpitRecorderController Tests")
@MainActor
struct CockpitRecorderControllerTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-cockpit-rec-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func initialTabPrefersRecorderOnlyOnCompactWhenEnabled() {
        #expect(AppState.resolveInitialTab(isCompactWidth: true, preferRecorderOnCompact: true) == .recorder)
        #expect(AppState.resolveInitialTab(isCompactWidth: true, preferRecorderOnCompact: false) == .map)
        #expect(AppState.resolveInitialTab(isCompactWidth: false, preferRecorderOnCompact: true) == .map)
        #expect(AppState.resolveInitialTab(isCompactWidth: false, preferRecorderOnCompact: false) == .map)
    }

    @Test func armStartStopTransitionsAndSerialBufferDrain() async throws {
        let root = try makeTempDir("transitions")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.chunkDurationSeconds = 1
        controller.configuredAircraftTail = "N12345"

        await controller.onAppear()
        #expect(controller.mode == .idle)
        #expect(controller.inputRoute.isExternal == true)

        await controller.arm()
        #expect(controller.mode == .armed)

        await controller.startRecording()
        #expect(controller.mode == .recording)
        #expect(controller.activeSessionID != nil)
        let startCalls = await mock.startStreamingCallCount
        #expect(startCalls == 1)

        // Emit PCM buffer immediately and stop with zero sleep (serial AsyncStream drains before finish)
        await mock.emitSampleBuffer()
        await controller.stopRecording()

        #expect(controller.mode == .idle)
        let stopCalls = await mock.stopCallCount
        #expect(stopCalls == 1)

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.manifest.sealed == true)
        #expect(loaded.manifest.aircraftTail == "N12345")
        #expect(loaded.chunks.count == 1)
        #expect(loaded.events.contains { $0.eventType == "recording_started" })
        #expect(loaded.events.contains { $0.eventType == "recording_stopped" })
        #expect(controller.savedBundles.count == 1)
    }

    @Test func startupFailureUnwindsCaptureAndSetsError() async throws {
        let root = try makeTempDir("unwind")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let silentBuiltInOnStop = AudioInputRouteInfo(
            portName: "iPhone Microphone",
            portType: AVAudioSession.Port.builtInMic.rawValue,
            isExternal: false
        )
        await mock.setRouteOnStop(silentBuiltInOnStop)
        await mock.setShouldThrowOnStart(true)
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )

        await controller.startRecording()
        if case .error = controller.mode {
            // expected
        } else {
            Issue.record("Expected error mode on startup failure, got \(controller.mode)")
        }
        let stopCalls = await mock.stopCallCount
        #expect(stopCalls == 1)
        #expect(controller.activeSessionID == nil)
        // Must reflect silent route change during unwind immediately before any new callback
        #expect(controller.inputRoute == silentBuiltInOnStop)

        // Verify idle route callback is restored after failed startup by emitting a distinct route
        let distinctPostFailUSB = AudioInputRouteInfo(
            portName: "USB-C Post-Fail Mic",
            portType: AVAudioSession.Port.usbAudio.rawValue,
            isExternal: true
        )
        await mock.emitRouteChange(distinctPostFailUSB)
        for _ in 0..<20 {
            if controller.inputRoute == distinctPostFailUSB { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.inputRoute == distinctPostFailUSB)
    }

    @Test func gpsSpeedAutoStartIgnoresStaleAndInvalidFixesAndPropagatesTail() async throws {
        let root = try makeTempDir("autostart")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.gpsAutoStartEnabled = true
        controller.autoStartSpeedKnots = 15.0
        controller.configuredAircraftTail = "N54321"

        await controller.arm()
        #expect(controller.mode == .armed)

        let now = Date()

        // Valid fix + valid speed updates currentSpeedKnots, followed by invalid speed clears stale speed
        let validSlow = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7213, longitude: -122.2207),
            altitude: 5, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: now
        )
        await controller.handleLocationUpdate(validSlow, now: now)
        #expect(controller.hasGPSFix == true)
        #expect(controller.currentSpeedKnots != nil)

        let invalidSpeedLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7213, longitude: -122.2207),
            altitude: 5, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: -1.0, timestamp: now
        )
        await controller.handleLocationUpdate(invalidSpeedLoc, now: now)
        #expect(controller.hasGPSFix == true)
        #expect(controller.currentSpeedKnots == nil)

        // Invalid horizontal accuracy (< 0) with fast speed must NOT trigger
        let invalidLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7213, longitude: -122.2207),
            altitude: 5,
            horizontalAccuracy: -1,
            verticalAccuracy: 5,
            course: 280,
            speed: 25.0,
            timestamp: now
        )
        await controller.handleLocationUpdate(invalidLoc, now: now)
        #expect(controller.mode == .armed)

        // Stale fast fix (> 15s old) must NOT trigger
        let staleLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7213, longitude: -122.2207),
            altitude: 5,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: 280,
            speed: 25.0,
            timestamp: now.addingTimeInterval(-30)
        )
        await controller.handleLocationUpdate(staleLoc, now: now)
        #expect(controller.mode == .armed)
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)

        // Fresh valid fix above threshold triggers recording with configured tail
        let fastLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7215, longitude: -122.2210),
            altitude: 10,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: 280,
            speed: 12.86,
            timestamp: now
        )
        await controller.handleLocationUpdate(fastLoc, now: now)
        #expect(controller.mode == .recording)

        let cruiseLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7220, longitude: -122.2220),
            altitude: 100,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: 280,
            speed: 35.0,
            timestamp: now.addingTimeInterval(1)
        )
        await controller.handleLocationUpdate(cruiseLoc, now: now.addingTimeInterval(1))
        await controller.stopRecording()

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.manifest.hasGPS == true)
        #expect(loaded.manifest.aircraftTail == "N54321")
        #expect(loaded.trackPoints.count == 2)
    }

    @Test func wiredCallbacksLogRouteChangeInterruptionAndResumeAudio() async throws {
        let root = try makeTempDir("resilience")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.chunkDurationSeconds = 60

        await controller.startRecording()

        // 1. Emit pre-interruption audio via wired onBufferAvailable callback
        await mock.emitSampleBuffer(amplitude: 250)

        // Simulate returning to the Recorder tab mid-flight: must NOT overwrite active callbacks
        await controller.onAppear()

        // 2. Fire route change via wired onRouteChange callback
        let builtIn = AudioInputRouteInfo(
            portName: "iPhone Microphone",
            portType: AVAudioSession.Port.builtInMic.rawValue,
            isExternal: false
        )
        await mock.emitRouteChange(builtIn)

        // 3. Fire interruption via wired onInterruptionGap callback and emit post-resume audio
        //    with zero sleep (serialized through the single ordered AudioStreamEvent queue).
        await mock.emitInterruption(.phoneCall)
        await mock.emitInterruption(.other("interruption_resumed"))
        await mock.emitSampleBuffer(amplitude: 400)

        let silentUSBOnDrain = AudioInputRouteInfo(
            portName: "USB-C Standby Adapter",
            portType: AVAudioSession.Port.usbAudio.rawValue,
            isExternal: true
        )
        await mock.setRouteOnStop(silentUSBOnDrain)

        await controller.stopRecording()
        // Immediately after stop, route refresh must pick up silentUSBOnDrain before any new callback
        #expect(controller.inputRoute == silentUSBOnDrain)

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(controller.inputRoute == silentUSBOnDrain)
        #expect(loaded.events.contains { $0.eventType == "usb_route_change" && $0.detail.contains("external=false") })
        #expect(loaded.events.contains { $0.eventType == "interruption_gap" && $0.detail.contains("phoneCall") })
        #expect(loaded.events.contains { $0.eventType == "interruption_gap" && $0.detail.contains("interruption_resumed") })
        #expect(loaded.chunks.count == 2)
        #expect(loaded.chunks.allSatisfy { $0.receiptVerified })

        // Verify chunk 0 holds pre-interruption samples (250) and chunk 1 holds post-resume samples (400)
        let chunk0Data = try Data(contentsOf: loaded.chunks[0].fileURL)
        let chunk1Data = try Data(contentsOf: loaded.chunks[1].fileURL)
        let sample0 = chunk0Data.subdata(in: 44..<46).withUnsafeBytes { $0.load(as: Int16.self) }
        let sample1 = chunk1Data.subdata(in: 44..<46).withUnsafeBytes { $0.load(as: Int16.self) }
        #expect(Int16(littleEndian: sample0) == 250)
        #expect(Int16(littleEndian: sample1) == 400)

        // Verify idle route callback is restored after stopRecording() by emitting a distinct route
        let distinctPostStopBuiltIn = AudioInputRouteInfo(
            portName: "Post-Stop Headset Mic",
            portType: AVAudioSession.Port.headsetMic.rawValue,
            isExternal: true
        )
        await mock.emitRouteChange(distinctPostStopBuiltIn)
        for _ in 0..<20 {
            if controller.inputRoute == distinctPostStopBuiltIn { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.inputRoute == distinctPostStopBuiltIn)
    }

    @Test func batchedLocationQueueDrainsInOrderOnStop() async throws {
        let root = try makeTempDir("locbatch")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date()
        let clockLock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { clockLock.withLock { $0 } }
        )
        controller.meterPollInterval = .milliseconds(15)
        await controller.startRecording()

        let loc1 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 100.0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 20, timestamp: t0
        )
        await controller.handleLocationUpdate(loc1, now: t0)

        // Advance clock past 60s so periodic battery_pct logs between valid altitude fixes
        clockLock.withLock { $0 = t0.addingTimeInterval(65) }
        try await Task.sleep(for: .milliseconds(50))

        // +10 m (~32.8 ft) in 2s => ~+984 FPM climb (must NOT be zeroed by battery log!)
        let loc2 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7220, longitude: -122.2210),
            altitude: 110.0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 281, speed: 25, timestamp: t0.addingTimeInterval(2)
        )
        // -5 m (~-16.4 ft) in 2s => ~-492 FPM descent
        let loc3 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7230, longitude: -122.2220),
            altitude: 105.0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 282, speed: 25, timestamp: t0.addingTimeInterval(4)
        )
        controller.enqueueLocationBatch([loc2, loc3])
        await controller.stopRecording()

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 3)
        #expect(loaded.trackPoints[0].latitude == 37.7210)
        #expect(loaded.trackPoints[1].latitude == 37.7220)
        #expect(loaded.trackPoints[1].verticalSpeedFPM > 900)
        #expect(loaded.trackPoints[2].verticalSpeedFPM < -400)
        let batteryEvents = loaded.events.filter { $0.eventType == "battery_pct" }
        #expect(batteryEvents.count >= 3)
    }

    @Test func gpsAutoStartFailureUnwindsWithoutDeadlock() async throws {
        let root = try makeTempDir("autostart-fail")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let silentBuiltInOnStop = AudioInputRouteInfo(
            portName: "iPhone Microphone",
            portType: AVAudioSession.Port.builtInMic.rawValue,
            isExternal: false
        )
        await mock.setRouteOnStop(silentBuiltInOnStop)
        await mock.setShouldThrowOnStart(true)
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.gpsAutoStartEnabled = true
        controller.autoStartSpeedKnots = 15.0

        await controller.arm()
        let fastLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7215, longitude: -122.2210),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 12.86, timestamp: Date()
        )
        controller.enqueueLocationBatch([fastLoc])

        // Poll briefly for locationConsumerTask to finish unwinding without hanging
        for _ in 0..<50 {
            if case .error = controller.mode { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error = controller.mode {
            // expected
        } else {
            Issue.record("Expected error mode after auto-start failure, got \(controller.mode)")
        }
        let stopCalls = await mock.stopCallCount
        #expect(stopCalls == 1)
    }

    @Test func liveGPSExpiresAfterLossOfUpdatesAndDistinguishesUSBVsHeadset() async throws {
        let usb = AudioInputRouteInfo(portName: "USB Audio", portType: AVAudioSession.Port.usbAudio.rawValue, isExternal: true)
        let headset = AudioInputRouteInfo(portName: "Headset", portType: AVAudioSession.Port.headsetMic.rawValue, isExternal: true)
        #expect(usb.isUSB == true)
        #expect(headset.isExternal == true)
        #expect(headset.isUSB == false)

        let root = try makeTempDir("gpsexpire")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        await controller.arm()
        let t0 = Date()
        let freshLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 10.0, timestamp: t0
        )
        await controller.handleLocationUpdate(freshLoc, now: t0)
        #expect(controller.hasGPSFix == true)
        #expect(controller.currentSpeedKnots != nil)

        // Simulate 20 seconds without GPS updates
        controller.expireStaleGPSIfNeeded(now: t0.addingTimeInterval(20))
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)
    }

    @Test func midFlightStorageWriteErrorImmediatelyTransitionsToError() async throws {
        let root = try makeTempDir("writeerr")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.chunkDurationSeconds = 1

        await controller.startRecording()
        #expect(controller.mode == .recording)

        // Remove the active bundle directory mid-flight so the next PCM write fails loudly
        let sessionDir = root.appendingPathComponent(controller.activeSessionID!, isDirectory: true)
        try FileManager.default.removeItem(at: sessionDir)

        await mock.emitSampleBuffer(amplitude: 300)

        for _ in 0..<50 {
            if case .error = controller.mode { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error = controller.mode {
            // expected immediate stop + error surface
        } else {
            Issue.record("Expected error mode after mid-flight write failure, got \(controller.mode)")
        }
        let stopCalls = await mock.stopCallCount
        #expect(stopCalls == 1)
    }

    @Test func armedGPSExpiresViaTimerAndClearsOnDisarm() async throws {
        let root = try makeTempDir("armed-expire")
        defer { try? FileManager.default.removeItem(at: root) }

        let clockLock = OSAllocatedUnfairLock<Date>(initialState: Date())
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { clockLock.withLock { $0 } }
        )
        controller.meterPollInterval = .milliseconds(20)
        controller.gpsAutoStartEnabled = true
        controller.autoStartSpeedKnots = 30.0

        await controller.arm()
        let t0 = clockLock.withLock { $0 }
        let slowFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: t0
        )
        await controller.handleLocationUpdate(slowFix, now: t0)
        #expect(controller.hasGPSFix == true)
        #expect(controller.currentSpeedKnots != nil)

        // Advance controllable clock past 15s and let armed timer expire telemetry automatically
        clockLock.withLock { $0 = t0.addingTimeInterval(20) }
        for _ in 0..<40 {
            if !controller.hasGPSFix { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)

        // Fresh fix appears, then disarm() clears live GPS telemetry immediately
        let t1 = clockLock.withLock { $0 }
        let freshFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: t1
        )
        await controller.handleLocationUpdate(freshFix, now: t1)
        #expect(controller.hasGPSFix == true)
        controller.disarm()
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)
    }

    @Test func startupWriteFailureDuringStartingUnwindsToError() async throws {
        let root = try makeTempDir("startup-write-fail")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )

        // During startStreamingRecording (while controller is still in .starting),
        // plant a directory at chunk-00000000.wav.part so PCM write fails with EISDIR
        // while events.jsonl writes still succeed; verify startup checks streamAppendError and unwinds.
        await mock.setOnStartStreamingHook {
            if let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
               let sessionDir = dirs.first {
                try? FileManager.default.createDirectory(
                    at: sessionDir.appendingPathComponent("chunk-00000000.wav.part"),
                    withIntermediateDirectories: true
                )
            }
            await mock.emitSampleBuffer(amplitude: 123)
            try? await Task.sleep(for: .milliseconds(50))
        }

        await controller.startRecording()
        if case .error = controller.mode {
            // expected immediate unwind before entering .recording
        } else {
            Issue.record("Expected error mode when PCM write fails during startup, got \(controller.mode)")
        }
        let stopCalls = await mock.stopCallCount
        #expect(stopCalls == 1)
    }

    @Test func queuedFixAfterDisarmAndPermissionDenialClearLiveGPS() async throws {
        let root = try makeTempDir("gps-cleanup")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.gpsAutoStartEnabled = true
        controller.autoStartSpeedKnots = 30.0

        await controller.arm()
        let now = Date()
        let slowFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: now
        )
        // Queue a fast fix and immediately disarm + re-arm in the same MainActor turn:
        // epoch invalidation must prevent the pre-disarm fix from auto-starting the new arm session.
        let fastPreDisarm = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 25.0, timestamp: now
        )
        controller.enqueueLocationBatch([fastPreDisarm])
        controller.disarm()
        await controller.arm()
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.mode == .armed)
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)
        controller.disarm()

        // Now test auto-start with microphone permission denied clears GPS display
        await mock.setPermissionGranted(false)
        await controller.arm()
        let fastFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7215, longitude: -122.2210),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 20.0, timestamp: now
        )
        await controller.handleLocationUpdate(fastFix, now: now)
        if case .error = controller.mode {
            // expected permission error
        } else {
            Issue.record("Expected error on permission denial, got \(controller.mode)")
        }
        #expect(controller.hasGPSFix == false)
        #expect(controller.currentSpeedKnots == nil)
    }

    @Test func interruptionDroppedOnFullQueueTriggersOverflowError() async throws {
        let root = try makeTempDir("overflow")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.audioStreamBufferCapacity = 2

        let gateState = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let gateEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        controller.audioConsumerGate = {
            await withCheckedContinuation { cont in
                gateState.withLock { $0 = cont }
                gateEntered.withLock { $0 = true }
            }
        }
        let errGateState = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let errGateEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let errDelivered = OSAllocatedUnfairLock<Bool>(initialState: false)
        controller.asyncErrorDeliveryGate = {
            await withCheckedContinuation { cont in
                errGateState.withLock { $0 = cont }
                errGateEntered.withLock { $0 = true }
            }
        }
        controller.onErrorDeliveryCompleted = {
            errDelivered.withLock { $0 = true }
        }

        await controller.startRecording()
        #expect(controller.mode == .recording)

        for _ in 0..<50 {
            if gateEntered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gateEntered.withLock({ $0 }) == true)

        // Fill capacity=2 queue with 2 PCM buffers (zero drops), then emit interruption as the sole overflowing event
        await mock.emitSampleBuffer(amplitude: 100)
        await mock.emitSampleBuffer(amplitude: 101)
        await mock.emitInterruption(.phoneCall)

        let sessionID = try #require(controller.activeSessionID)

        // Release consumer gate while asyncErrorDeliveryGate STILL holds async error delivery:
        // stopRecording() MUST detect overflow purely via synchronous overflowLatch!
        gateState.withLock {
            $0?.resume()
            $0 = nil
        }
        await controller.stopRecording()

        if case .error(let message) = controller.mode {
            #expect(message.contains("overflow"))
        } else {
            Issue.record("Expected overflow error mode via synchronous overflowLatch, got \(controller.mode)")
        }

        let bundleDir = root.appendingPathComponent(sessionID, isDirectory: true)
        let loaded = try FlightBundleReader.read(bundleURL: bundleDir)
        #expect(loaded.manifest.sealed == false)

        // Wait until Session A's delayed error task has actually entered asyncErrorDeliveryGate
        for _ in 0..<50 {
            if errGateEntered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(errGateEntered.withLock({ $0 }) == true)

        // Start a fresh Session B before releasing Session A's delayed overflow notification:
        // Session A's stale notification must NOT stop or corrupt Session B!
        controller.audioConsumerGate = nil
        controller.asyncErrorDeliveryGate = nil
        controller.onErrorDeliveryCompleted = nil
        controller.audioStreamBufferCapacity = 256
        controller.chunkDurationSeconds = 1

        await controller.startRecording()
        #expect(controller.mode == .recording)

        errGateState.withLock {
            $0?.resume()
            $0 = nil
        }
        for _ in 0..<50 {
            if errDelivered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(errDelivered.withLock({ $0 }) == true)
        #expect(controller.mode == .recording)

        await mock.emitSampleBuffer(amplitude: 333)
        await controller.stopRecording()
        #expect(controller.mode == .idle)

        let sessionBURL = try #require(controller.lastCompletedBundleURL)
        let loadedB = try FlightBundleReader.read(bundleURL: sessionBURL)
        #expect(loadedB.manifest.sealed == true)
        #expect(loadedB.chunks.count == 1)
    }

    @Test func delayedErrorStopTaskDoesNotStopSubsequentSessionB() async throws {
        let root = try makeTempDir("stop-task-race")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )
        controller.chunkDurationSeconds = 1

        let preCheckGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let preCheckEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let stopTaskDone = OSAllocatedUnfairLock<Bool>(initialState: false)

        controller.stopTaskPreCheckGate = {
            await withCheckedContinuation { cont in
                preCheckGate.withLock { $0 = cont }
                preCheckEntered.withLock { $0 = true }
            }
        }
        controller.onStopTaskCompleted = {
            stopTaskDone.withLock { $0 = true }
        }

        // Start Session A and trigger a storage write error via consumer
        await controller.startRecording()
        let sessionAID = try #require(controller.activeSessionID)
        let sessionADir = root.appendingPathComponent(sessionAID, isDirectory: true)
        try FileManager.default.removeItem(at: sessionADir)
        await mock.emitSampleBuffer(amplitude: 111)

        // Wait until Session A's errorStopTask is paused right before the flightID check
        for _ in 0..<50 {
            if preCheckEntered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(preCheckEntered.withLock({ $0 }) == true)

        // Manually stop Session A, then start Session B with clean hooks
        await controller.stopRecording()
        controller.stopTaskPreCheckGate = nil
        controller.onStopTaskCompleted = nil

        await controller.startRecording()
        #expect(controller.mode == .recording)

        // Release Session A's paused stop task and await its completion: must NOT stop Session B!
        preCheckGate.withLock {
            $0?.resume()
            $0 = nil
        }
        for _ in 0..<50 {
            if stopTaskDone.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stopTaskDone.withLock({ $0 }) == true)
        #expect(controller.mode == .recording)

        await mock.emitSampleBuffer(amplitude: 555)
        await controller.stopRecording()
        #expect(controller.mode == .idle)

        let sessionBURL = try #require(controller.lastCompletedBundleURL)
        let loadedB = try FlightBundleReader.read(bundleURL: sessionBURL)
        #expect(loadedB.manifest.sealed == true)
        #expect(loadedB.chunks.count == 1)
    }

    @Test func phaseTransitionPersistsPhaseMarkerToBundle() async throws {
        let root = try makeTempDir("phase-marker")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let clockLock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { clockLock.withLock { $0 } }
        )

        await controller.startRecording()

        // 1. Speed ~10 kt (5.2 m/s) triggers preflight -> taxi marker
        let taxiLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7215, longitude: -122.2205),
            altitude: 10.0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.2, timestamp: t0
        )
        await controller.handleLocationUpdate(taxiLoc, now: t0)

        // 2. 35s later (past 30s hysteresis), speed ~50 kt (26 m/s) + climb (+50 m in 5s -> +1968 FPM avg) triggers taxi -> takeoff
        let tClimb1 = t0.addingTimeInterval(35)
        clockLock.withLock { $0 = tClimb1 }
        let climbLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7250, longitude: -122.2250),
            altitude: 200.0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 26.0, timestamp: tClimb1
        )
        await controller.handleLocationUpdate(climbLoc, now: tClimb1)
        await controller.stopRecording()

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.phaseMarkers.count == 2)
        #expect(loaded.phaseMarkers[0].phase == FlightPhaseType.taxi.rawValue)
        #expect(abs(loaded.phaseMarkers[0].startTimestamp.timeIntervalSince1970 - t0.timeIntervalSince1970) < 0.01)
        #expect(loaded.phaseMarkers[0].latitude == 37.7215)
        #expect(loaded.phaseMarkers[0].longitude == -122.2205)

        #expect(loaded.phaseMarkers[1].phase == FlightPhaseType.takeoff.rawValue)
        #expect(abs(loaded.phaseMarkers[1].startTimestamp.timeIntervalSince1970 - tClimb1.timeIntervalSince1970) < 0.01)
        #expect(loaded.phaseMarkers[1].latitude == 37.7250)
        #expect(loaded.phaseMarkers[1].longitude == -122.2250)
    }

    @Test func preSessionCachedFixIsIgnoredAfterManualStart() async throws {
        let root = try makeTempDir("presession-fix")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { t0 }
        )

        await controller.startRecording()
        #expect(controller.mode == .recording)

        // Cached fix from 5 seconds BEFORE manual start must be rejected from track/GPS persistence
        let cachedPreSessionFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7200, longitude: -122.2190),
            altitude: 15, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: t0.addingTimeInterval(-5)
        )
        await controller.handleLocationUpdate(cachedPreSessionFix, now: t0)

        // Fix inside session window (>= recordingStartDate) IS persisted
        let inSessionFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7215, longitude: -122.2205),
            altitude: 20, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 6.0, timestamp: t0.addingTimeInterval(1)
        )
        await controller.handleLocationUpdate(inSessionFix, now: t0.addingTimeInterval(1))
        await controller.stopRecording()

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 1)
        #expect(loaded.trackPoints[0].latitude == 37.7215)
        #expect(loaded.trackPoints[0].longitude == -122.2205)
    }

    @Test func enqueueLocationBatchUsesInjectedClockAtExactFifteenSecondBoundary() async throws {
        let root = try makeTempDir("clock-boundary")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { t0 }
        )
        await controller.arm()
        #expect(controller.mode == .armed)

        // Just over 15s old relative to t0 (and far from wall time) must remain armed
        let tooOldFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 15.0, timestamp: t0.addingTimeInterval(-15.1)
        )
        controller.enqueueLocationBatch([tooOldFix])
        try await Task.sleep(for: .milliseconds(80))
        #expect(controller.mode == .armed)

        // Exactly 15.0s old relative to t0 must trigger auto-start and appear first in sealed track
        let boundaryFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7222, longitude: -122.2211),
            altitude: 15, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 15.0, timestamp: t0.addingTimeInterval(-15.0)
        )
        controller.enqueueLocationBatch([boundaryFix])
        for _ in 0..<40 {
            if controller.mode == .recording { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.mode == .recording)

        await controller.stopRecording()
        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 1)
        #expect(loaded.trackPoints[0].latitude == 37.7222)
        #expect(loaded.trackPoints[0].longitude == -122.2211)
    }

    @Test func batteryLevelRefreshesWhileArmedWithoutStartingAudioCapture() async throws {
        let root = try makeTempDir("armed-battery")
        defer { try? FileManager.default.removeItem(at: root) }

        let battLock = OSAllocatedUnfairLock<Int>(initialState: 92)
        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            batteryLevelProvider: { battLock.withLock { $0 } }
        )
        controller.meterPollInterval = .milliseconds(20)

        await controller.arm()
        #expect(controller.mode == .armed)
        #expect(controller.batteryPercent == 92)

        battLock.withLock { $0 = 77 }
        for _ in 0..<40 {
            if controller.batteryPercent == 77 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.batteryPercent == 77)
        #expect(await mock.startStreamingCallCount == 0)
        controller.disarm()
    }

    @Test func manualStartupPreservesInSessionFixesAndFiltersPreSessionFixes() async throws {
        let root = try makeTempDir("manual-startup-fixes")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_760_100_000)
        let clockLock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let startEntered = AsyncLatch()
        let startGate = AsyncLatch()

        let mock = MockCockpitAudioCapture()
        await mock.setOnStartStreamingHook {
            startEntered.signal()
            await startGate.wait()
        }

        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { clockLock.withLock { $0 } }
        )

        await controller.arm()
        #expect(controller.mode == .armed)

        let startTask = Task {
            await controller.startRecording()
        }

        await startEntered.wait()
        #expect(controller.mode == .starting)

        let preSessionFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7100, longitude: -122.2100),
            altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 5.0, timestamp: t0.addingTimeInterval(-5)
        )
        let inSessionFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7250, longitude: -122.2250),
            altitude: 25, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 8.0, timestamp: t0.addingTimeInterval(1)
        )
        clockLock.withLock { $0 = t0.addingTimeInterval(1) }
        controller.enqueueLocationBatch([preSessionFix, inSessionFix])
        try await Task.sleep(for: .milliseconds(50))

        startGate.signal()
        await startTask.value
        #expect(controller.mode == .recording)

        await controller.stopRecording()
        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 1)
        #expect(loaded.trackPoints[0].latitude == 37.7250)
        #expect(loaded.trackPoints[0].longitude == -122.2250)
    }

    @Test func routeBadgeUpdatesWhileArmedWithoutStartingAudioCapture() async throws {
        let root = try makeTempDir("armed-route")
        defer { try? FileManager.default.removeItem(at: root) }

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false
        )

        await controller.arm()
        #expect(controller.mode == .armed)
        #expect(controller.inputRoute.isExternal == true)

        let builtInRoute = AudioInputRouteInfo(
            portName: "iPhone Microphone",
            portType: AVAudioSession.Port.builtInMic.rawValue,
            isExternal: false
        )
        await mock.emitRouteChange(builtInRoute)

        for _ in 0..<40 {
            if controller.inputRoute == builtInRoute { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.inputRoute == builtInRoute)
        #expect(controller.mode == .armed)
        #expect(await mock.startStreamingCallCount == 0)
        controller.disarm()
    }

    @Test func manualStartupWithPausedAppendWaitsForAllBufferedFixesBeforeSealingOnStop() async throws {
        let root = try makeTempDir("manual-startup-interleaved-stop")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_760_200_000)
        let clockLock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let startEntered = AsyncLatch()
        let startGate = AsyncLatch()
        let appendEntered = AsyncLatch()
        let appendGate = AsyncLatch()

        let mock = MockCockpitAudioCapture()
        await mock.setOnStartStreamingHook {
            startEntered.signal()
            await startGate.wait()
        }

        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { clockLock.withLock { $0 } }
        )
        let hookCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        controller.beforeAppendTrackPointHook = {
            let callIndex = hookCalls.withLock { c -> Int in
                c += 1
                return c
            }
            if callIndex == 1 {
                appendEntered.signal()
                await appendGate.wait()
            }
        }

        await controller.arm()
        let startTask = Task { await controller.startRecording() }
        await startEntered.wait()

        clockLock.withLock { $0 = t0.addingTimeInterval(2) }
        let fix1 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7210, longitude: -122.2200),
            altitude: 20, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 6.0, timestamp: t0.addingTimeInterval(1)
        )
        let fix2 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7230, longitude: -122.2220),
            altitude: 30, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 9.0, timestamp: t0.addingTimeInterval(2)
        )
        controller.enqueueLocationBatch([fix1, fix2])
        try await Task.sleep(for: .milliseconds(50))

        startGate.signal()
        await appendEntered.wait()
        #expect(controller.mode == .recording)

        // Deliver a third fix WHILE startup replay is paused inside fix1 append; must queue FIFO behind fix2
        let fix3Handled = AsyncLatch()
        controller.onDidHandleLocationUpdateHook = { fix3Handled.signal() }
        clockLock.withLock { $0 = t0.addingTimeInterval(3) }
        let fix3 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7260, longitude: -122.2250),
            altitude: 40, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 11.0, timestamp: t0.addingTimeInterval(3)
        )
        controller.enqueueLocationBatch([fix3])
        await fix3Handled.wait()
        controller.onDidHandleLocationUpdateHook = nil

        let stopTask = Task { await controller.stopRecording() }
        for _ in 0..<40 {
            if controller.mode == .stopping { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.mode == .stopping)

        appendGate.signal()
        await startTask.value
        await stopTask.value
        #expect(controller.mode == .idle)

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 3)
        #expect(loaded.trackPoints[0].latitude == 37.7210)
        #expect(loaded.trackPoints[1].latitude == 37.7230)
        #expect(loaded.trackPoints[2].latitude == 37.7260)
    }

    @Test func autoStartWithImmediateStopStillPersistsTriggeringBoundaryFix() async throws {
        let root = try makeTempDir("autostart-immediate-stop")
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_760_300_000)
        let enteredRecording = AsyncLatch()
        let resumeAfterStop = AsyncLatch()

        let mock = MockCockpitAudioCapture()
        let controller = CockpitRecorderController(
            audioCapture: mock,
            bundlesRootURL: root,
            enableCoreLocation: false,
            nowProvider: { t0 }
        )
        controller.onDidEnterRecordingHook = {
            enteredRecording.signal()
            await resumeAfterStop.wait()
        }

        await controller.arm()
        #expect(controller.mode == .armed)

        // Exact 15.0s boundary fix predating recordingStartDate (t0)
        let boundaryFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7244, longitude: -122.2233),
            altitude: 18, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 280, speed: 15.0, timestamp: t0.addingTimeInterval(-15.0)
        )
        controller.enqueueLocationBatch([boundaryFix])

        await enteredRecording.wait()
        #expect(controller.mode == .recording)

        // Force Stop immediately after .recording is published but before startRecording() returns to auto-start
        let stopTask = Task { await controller.stopRecording() }
        for _ in 0..<40 {
            if controller.mode == .stopping { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.mode == .stopping)

        resumeAfterStop.signal()
        await stopTask.value
        #expect(controller.mode == .idle)

        let bundleURL = try #require(controller.lastCompletedBundleURL)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL)
        #expect(loaded.trackPoints.count == 1)
        #expect(loaded.trackPoints[0].latitude == 37.7244)
        #expect(loaded.trackPoints[0].longitude == -122.2233)
    }
}
