//
//  ReplayEngine.swift
//  efb-212
//
//  Playback coordinator for track replay -- single source of truth time model.
//  Synchronizes map position, audio playback, and transcript highlighting.
//  Advances at configurable speeds (1x, 2x, 4x, 8x) with GPS interpolation.
//
//  REPLAY-01: Time model drives all synchronized state.
//  REPLAY-02: Interpolation between GPS track points for smooth animation.
//

import Foundation
import CoreLocation
import AVFoundation
import Observation

/// Phase marker position on the scrub bar timeline.
struct PhaseMarkerFraction: Sendable {
    let phase: String
    let fraction: Double
}

@Observable
@MainActor
final class ReplayEngine {

    // MARK: - Public Properties (source of truth)

    /// Current playback position in seconds from recording start (THE source of truth)
    private(set) var currentPosition: TimeInterval = 0

    /// Whether playback is active
    private(set) var isPlaying: Bool = false

    /// Playback speed multiplier: 1x, 2x, 4x, 8x
    private(set) var playbackSpeed: Float = 1.0

    /// Audio muted at 4x/8x because AVAudioPlayer max rate is 2.0
    private(set) var audioMuted: Bool = false

    /// Interpolated GPS coordinate at current position
    private(set) var currentCoordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)

    /// Altitude at current position -- feet MSL
    private(set) var currentAltitude: Double = 0

    /// Ground speed at current position -- knots
    private(set) var currentSpeed: Double = 0

    /// Heading at current position -- degrees true
    private(set) var currentHeading: Double = 0

    /// Index into transcriptSegments array for the active segment, nil if between segments
    private(set) var currentTranscriptIndex: Int? = nil

    /// Total duration of the flight recording -- seconds
    private(set) var totalDuration: TimeInterval = 0

    /// Phase marker fractional positions along the timeline (for scrub bar markers)
    private(set) var phaseMarkerFractions: [PhaseMarkerFraction] = []

    // MARK: - Diagnostic Properties (for tests)

    /// Number of loaded track points (for test verification)
    var trackPointCount: Int { trackPoints.count }

    /// Number of loaded transcript segments (for test verification)
    var transcriptSegmentCount: Int { transcriptSegments.count }

    /// Number of loaded phase markers (for test verification)
    var phaseMarkerCount: Int { phaseMarkers.count }

    /// Active private staged audio file attached to the player, if any.
    var activeAudioURL: URL? { audioPlayer?.url }

    /// Current playback timestamp inside the attached audio file, if loaded.
    var currentAudioTime: TimeInterval? { audioPlayer?.currentTime }

    private final class StagedAudioLifetime: @unchecked Sendable {
        let staged: StagedAudioFile
        init(_ staged: StagedAudioFile) {
            self.staged = staged
        }
        deinit {
            staged.cleanup()
        }
    }

    // MARK: - Loaded Data (readable by replay UI, written only during loadFlight)

    private(set) var trackPoints: [TrackPointRecord] = []
    private(set) var transcriptSegments: [TranscriptSegmentRecord] = []
    private var phaseMarkers: [PhaseMarkerRecord] = []
    private var audioPlayer: AVAudioPlayer?
    private var stagedAudioLifetime: StagedAudioLifetime?
    private var playbackTimer: Timer?
    private var recordingStartTime: Date = Date()
    private var audioStartOffset: TimeInterval = 0
    private var tickCount: Int = 0

    // MARK: - Init

    init() {}

    // MARK: - Public Methods

    /// Load flight data from RecordingDatabase and optionally stage audio inside `trustedAudioRoot`
    /// into a private snapshot owned for the replay player's lifetime.
    func loadFlight(
        flightID: UUID,
        recordingDB: RecordingDatabase,
        audioURL: URL?,
        trustedAudioRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        flightStartDate: Date? = nil
    ) throws {
        let staged: StagedAudioFile?
        if let audioURL {
            do {
                staged = try FlightBundleReader.stageRegularFile(
                    from: audioURL,
                    trustedRoot: trustedAudioRoot,
                    fileNamePrefix: "replay-audio"
                )
            } catch FlightBundleError.audioFileNotFound {
                staged = nil
            }
        } else {
            staged = nil
        }
        try loadFlight(
            flightID: flightID,
            recordingDB: recordingDB,
            stagedAudio: staged,
            flightStartDate: flightStartDate
        )
    }

    /// Load flight data from RecordingDatabase using an already-staged private audio snapshot
    /// (`StagedAudioFile`), owning and cleaning up its temporary directory when replay ends.
    func loadFlight(
        flightID: UUID,
        recordingDB: RecordingDatabase,
        stagedAudio: StagedAudioFile?,
        flightStartDate: Date? = nil,
        afterTranscriptRead: (@Sendable () throws -> Void)? = nil
    ) throws {
        cleanup()
        do {
            // Fetch track points, transcripts, and phase markers within one atomic GRDB read snapshot
            let snapshot = try recordingDB.flightSummarySnapshot(
                forFlight: flightID,
                afterTranscriptRead: afterTranscriptRead
            )
            trackPoints = snapshot.trackPoints
            transcriptSegments = snapshot.transcriptSegments
            phaseMarkers = snapshot.phaseMarkers

            let transcriptOrigin = transcriptSegments.first.map {
                $0.timestamp.addingTimeInterval(-max(0, $0.audioStartTime))
            }
            recordingStartTime = [flightStartDate, trackPoints.first?.timestamp, transcriptOrigin]
                .compactMap { $0 }
                .min() ?? Date()
            let audioOrigin = transcriptOrigin ?? flightStartDate
            audioStartOffset = audioOrigin.map {
                max(0, $0.timeIntervalSince(recordingStartTime))
            } ?? 0

            // Compute total duration across the latest endpoint of track, audio, and transcripts
            // relative to the shared recordingStartTime origin.
            var resolvedDuration: TimeInterval = 0
            if let last = trackPoints.last {
                resolvedDuration = max(resolvedDuration, last.timestamp.timeIntervalSince(recordingStartTime))
            }

            // Set up AVAudioPlayer from private staged regular file copy
            if let stagedAudio {
                let player = try AVAudioPlayer(contentsOf: stagedAudio.fileURL)
                player.enableRate = true
                player.prepareToPlay()
                audioPlayer = player
                stagedAudioLifetime = StagedAudioLifetime(stagedAudio)
                if player.duration > 0 {
                    resolvedDuration = max(resolvedDuration, audioStartOffset + player.duration)
                }
            }
            if let maxEnd = transcriptSegments.map(\.audioEndTime).max(), maxEnd > 0 {
                resolvedDuration = max(resolvedDuration, audioStartOffset + maxEnd)
            }
            totalDuration = resolvedDuration

            // Compute phase marker fractions after totalDuration is resolved (including audio-only flights)
            computePhaseMarkerFractions()

            // Reset position and update derived state
            currentPosition = 0
            updateDerivedState()
        } catch {
            stagedAudio?.cleanup()
            throw error
        }
    }

    /// Start playback at current position and speed.
    func play() {
        isPlaying = true

        // Sync audio to current position (respecting audioStartOffset)
        syncAudioToPosition()

        // Start 20Hz timer for tick updates
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    /// Pause playback.
    func pause() {
        isPlaying = false
        audioPlayer?.pause()
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    /// Seek to a specific position (clamped to 0...totalDuration).
    func seekTo(_ position: TimeInterval) {
        currentPosition = min(max(position, 0), totalDuration)
        syncAudioToPosition()
        updateDerivedState()
    }

    /// Set playback speed. Mutes audio at 4x/8x (AVAudioPlayer max rate is 2.0).
    func setSpeed(_ speed: Float) {
        playbackSpeed = speed

        if speed <= 2.0 {
            audioMuted = false
            audioPlayer?.rate = speed
            audioPlayer?.volume = 1.0
        } else {
            audioMuted = true
            // Keep audio at 2x so it stays roughly in sync, but muted
            audioPlayer?.rate = 2.0
            audioPlayer?.volume = 0
        }
    }

    /// Interpolate GPS position between track points at a given time offset.
    /// Returns coordinate, heading, altitude, and speed.
    func interpolatedPosition(at time: TimeInterval) -> (coordinate: CLLocationCoordinate2D, heading: Double, altitude: Double, speed: Double) {
        guard !trackPoints.isEmpty else {
            return (CLLocationCoordinate2D(latitude: 0, longitude: 0), 0, 0, 0)
        }

        // Edge case: only one track point
        guard trackPoints.count > 1 else {
            let p = trackPoints[0]
            return (CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude), p.courseDegrees, p.altitudeFeet, p.groundSpeedKnots)
        }

        let targetTime = recordingStartTime.addingTimeInterval(time)

        // Before first point
        if targetTime <= trackPoints.first!.timestamp {
            let p = trackPoints[0]
            return (CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude), p.courseDegrees, p.altitudeFeet, p.groundSpeedKnots)
        }

        // After last point
        if targetTime >= trackPoints.last!.timestamp {
            let p = trackPoints[trackPoints.count - 1]
            return (CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude), p.courseDegrees, p.altitudeFeet, p.groundSpeedKnots)
        }

        // Binary search for bracketing points
        var lo = 0
        var hi = trackPoints.count - 1
        while lo < hi - 1 {
            let mid = (lo + hi) / 2
            if trackPoints[mid].timestamp <= targetTime {
                lo = mid
            } else {
                hi = mid
            }
        }

        let p1 = trackPoints[lo]
        let p2 = trackPoints[hi]

        // Linear interpolation factor
        let interval = p2.timestamp.timeIntervalSince(p1.timestamp)
        let fraction = interval > 0 ? targetTime.timeIntervalSince(p1.timestamp) / interval : 0

        let lat = p1.latitude + (p2.latitude - p1.latitude) * fraction
        let lon = p1.longitude + (p2.longitude - p1.longitude) * fraction
        let alt = p1.altitudeFeet + (p2.altitudeFeet - p1.altitudeFeet) * fraction
        let spd = p1.groundSpeedKnots + (p2.groundSpeedKnots - p1.groundSpeedKnots) * fraction
        let hdg = p1.courseDegrees + (p2.courseDegrees - p1.courseDegrees) * fraction

        return (CLLocationCoordinate2D(latitude: lat, longitude: lon), hdg, alt, spd)
    }

    /// Expose tick for testing. In production, called by Timer at 20Hz.
    /// Bypasses isPlaying guard to allow deterministic unit testing.
    func testTick() {
        currentPosition += 0.05 * Double(playbackSpeed)
        if currentPosition >= totalDuration {
            currentPosition = totalDuration
        }
        updateDerivedState()
    }

    /// Invalidate timer, stop audio, release staged copy and resources.
    func cleanup() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        audioPlayer?.stop()
        audioPlayer = nil
        stagedAudioLifetime = nil
        audioStartOffset = 0
        isPlaying = false
    }

    // MARK: - Private Methods

    /// Advance playback position by one tick (0.05s * playbackSpeed).
    private func tick() {
        guard isPlaying else { return }

        currentPosition += 0.05 * Double(playbackSpeed)

        // Clamp to end of flight
        if currentPosition >= totalDuration {
            currentPosition = totalDuration
            pause()
        }

        updateDerivedState()

        // Keep audio synchronized across audioStartOffset boundaries and correct drift every ~5s
        tickCount += 1
        let audioTime = currentPosition - audioStartOffset
        if isPlaying, let player = audioPlayer, !audioMuted {
            if audioTime < 0 || audioTime >= player.duration {
                if player.isPlaying {
                    player.pause()
                }
            } else if !player.isPlaying {
                player.currentTime = audioTime
                player.play()
            } else if tickCount % 100 == 0 {
                let drift = abs(audioTime - player.currentTime)
                if drift > 0.2 {
                    player.currentTime = audioTime
                }
            }
        }
    }

    /// Update all derived state from currentPosition.
    private func updateDerivedState() {
        let result = interpolatedPosition(at: currentPosition)
        currentCoordinate = result.coordinate
        currentHeading = result.heading
        currentAltitude = result.altitude
        currentSpeed = result.speed

        // Find active transcript segment relative to audioStartOffset
        let audioTime = currentPosition - audioStartOffset
        currentTranscriptIndex = transcriptSegments.firstIndex { segment in
            audioTime >= segment.audioStartTime && audioTime < segment.audioEndTime
        }
    }

    /// Sync AVAudioPlayer currentTime to currentPosition relative to audioStartOffset.
    private func syncAudioToPosition() {
        guard let player = audioPlayer else { return }
        let audioTime = currentPosition - audioStartOffset
        if audioTime < 0 || audioTime >= player.duration {
            if player.isPlaying {
                player.pause()
            }
            player.currentTime = max(0, min(audioTime, player.duration))
        } else {
            player.currentTime = audioTime
            if isPlaying, !audioMuted, !player.isPlaying {
                player.play()
            }
        }
    }

    /// Compute phase marker fractional positions along the timeline for scrub bar display.
    private func computePhaseMarkerFractions() {
        guard totalDuration > 0 else {
            phaseMarkerFractions = []
            return
        }

        phaseMarkerFractions = phaseMarkers.map { marker in
            let offset = marker.startTimestamp.timeIntervalSince(recordingStartTime)
            let fraction = offset / totalDuration
            return PhaseMarkerFraction(phase: marker.phase, fraction: max(0, min(1, fraction)))
        }
    }
}
