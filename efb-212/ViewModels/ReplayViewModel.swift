//
//  ReplayViewModel.swift
//  efb-212
//
//  UI state wrapper around ReplayEngine for the track replay view.
//  Manages panel visibility, auto-follow toggle, speed picker, loading state.
//  @Observable @MainActor per project conventions.
//

import Foundation
import Observation

@Observable
@MainActor
final class ReplayViewModel {

    // MARK: - Replay Engine (source of truth for playback state)

    let replayEngine = ReplayEngine()

    // MARK: - UI State

    /// Right panel visibility -- transcript panel expanded/collapsed
    var isTranscriptPanelExpanded: Bool = true

    /// Map auto-centers on replay marker; user pan disables, re-center button re-enables
    var autoFollow: Bool = true

    /// Whether the speed picker popover is shown
    var showSpeedPicker: Bool = false

    /// Loading state while flight data is fetched from RecordingDatabase
    var isLoading: Bool = true

    /// Error message if flight data load fails
    var loadError: String?

    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0

    // MARK: - Constants

    /// Available playback speeds per user decision
    static let availableSpeeds: [Float] = [1.0, 2.0, 4.0, 8.0]

    // MARK: - Methods

    private nonisolated static func resolveCandidateAudioURL(
        storedPath: String?,
        recordingsRoot: URL?,
        appSupportRoot: URL?
    ) -> (candidateURL: URL, rawRecordingsRoot: URL)? {
        guard let storedPath, !storedPath.isEmpty else { return nil }
        let fm = FileManager.default
        let resolvedAppSupport = appSupportRoot ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let rawRecordingsRoot = recordingsRoot ?? FlightBundleImporter.defaultRecordingsDirectory()

        let candidateURL: URL
        if storedPath.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: storedPath)
        } else if let resolvedAppSupport {
            candidateURL = resolvedAppSupport
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .appendingPathComponent(storedPath)
        } else {
            return nil
        }
        return (candidateURL, rawRecordingsRoot)
    }

    /// Resolve stored audio path and require the target to be a regular non-symlink file inside
    /// the app-owned recordings root, rejecting symlink escapes and intra-root aliases.
    nonisolated static func resolveTrustedAudioURL(
        storedPath: String?,
        recordingsRoot: URL? = nil,
        appSupportRoot: URL? = nil
    ) -> URL? {
        guard let resolved = resolveCandidateAudioURL(
            storedPath: storedPath,
            recordingsRoot: recordingsRoot,
            appSupportRoot: appSupportRoot
        ),
              let opened = try? FlightBundleReader.openTrustedRegularFileFD(
                  from: resolved.candidateURL,
                  trustedRoot: resolved.rawRecordingsRoot
              ) else {
            return nil
        }
        Darwin.close(opened.fd)
        return opened.canonicalURL
    }

    /// Validate stored audio path within `recordingsRoot` without following symlinks and stage a
    /// private regular-file copy for `ReplayEngine` so playback cannot suffer TOCTOU file swaps.
    nonisolated static func stageTrustedAudio(
        storedPath: String?,
        recordingsRoot: URL? = nil,
        appSupportRoot: URL? = nil,
        stagingParentDirectory: URL? = nil,
        onBlockCopied: (@Sendable (Int) throws -> Void)? = nil
    ) throws -> StagedAudioFile? {
        guard let storedPath, !storedPath.isEmpty else {
            return nil
        }
        guard let resolved = resolveCandidateAudioURL(
            storedPath: storedPath,
            recordingsRoot: recordingsRoot,
            appSupportRoot: appSupportRoot
        ) else {
            throw FlightBundleError.invalidManifest("Could not resolve recordings directory for flight audio.")
        }
        do {
            return try FlightBundleReader.stageRegularFile(
                from: resolved.candidateURL,
                trustedRoot: resolved.rawRecordingsRoot,
                fileNamePrefix: "replay-audio",
                stagingParentDirectory: stagingParentDirectory,
                onBlockCopied: onBlockCopied
            )
        } catch FlightBundleError.audioFileNotFound {
            return nil
        }
    }

    /// Load flight data from RecordingDatabase and stage any optional audio file off the main actor.
    /// Stages audioFileURL strictly within Application Support/efb-212/recordings/ before attaching playback.
    @discardableResult
    func loadFlight(
        flightRecord: SchemaV1.FlightRecord,
        appState: AppState,
        recordingDatabase: RecordingDatabase? = nil,
        audioStager: (@Sendable (String?) async throws -> StagedAudioFile?)? = nil
    ) -> Task<Void, Never>? {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        let myGen = loadGeneration

        replayEngine.cleanup()
        isLoading = true
        loadError = nil

        guard !appState.isFlightQuarantined(flightRecord.id) else {
            loadError = "Flight replay is unavailable while recovery quarantine is active."
            isLoading = false
            return nil
        }

        guard let recordingDB = recordingDatabase ?? appState.getOrCreateRecordingDatabase() else {
            loadError = "Could not access recording database."
            isLoading = false
            return nil
        }

        let flightID = flightRecord.id
        let flightStartDate = flightRecord.startDate
        let storedAudioPath = flightRecord.audioFileURL
        let stager: @Sendable (String?) async throws -> StagedAudioFile? = audioStager ?? { path in
            try Self.stageTrustedAudio(storedPath: path)
        }

        let task = Task { [weak self] in
            let stagingWorker = Task.detached(priority: .userInitiated) {
                try await stager(storedAudioPath)
            }
            let stagedAudio: StagedAudioFile?
            do {
                stagedAudio = try await withTaskCancellationHandler {
                    try await stagingWorker.value
                } onCancel: {
                    stagingWorker.cancel()
                }
            } catch is CancellationError {
                guard let self, self.loadGeneration == myGen else { return }
                self.isLoading = false
                return
            } catch {
                guard let self, self.loadGeneration == myGen else { return }
                if Task.isCancelled {
                    self.isLoading = false
                    return
                }
                self.loadError = "Failed to stage flight audio: \(error.localizedDescription)"
                self.isLoading = false
                return
            }

            guard let self else {
                stagedAudio?.cleanup()
                return
            }
            guard self.loadGeneration == myGen else {
                stagedAudio?.cleanup()
                return
            }
            guard !Task.isCancelled else {
                stagedAudio?.cleanup()
                self.isLoading = false
                return
            }

            guard !appState.isFlightQuarantined(flightID) else {
                stagedAudio?.cleanup()
                self.loadError = "Flight replay is unavailable while recovery quarantine is active."
                self.isLoading = false
                return
            }

            do {
                try self.replayEngine.loadFlight(
                    flightID: flightID,
                    recordingDB: recordingDB,
                    stagedAudio: stagedAudio,
                    flightStartDate: flightStartDate
                )
                self.isLoading = false
            } catch {
                self.loadError = "Failed to load flight data: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
        loadTask = task
        return task
    }

    /// Toggle play/pause state.
    func togglePlayPause() {
        if replayEngine.isPlaying {
            replayEngine.pause()
        } else {
            replayEngine.play()
        }
    }

    /// Select a new playback speed and dismiss speed picker.
    func selectSpeed(_ speed: Float) {
        replayEngine.setSpeed(speed)
        showSpeedPicker = false
    }

    /// User panned the map -- disable auto-follow.
    func onUserPan() {
        autoFollow = false
    }

    /// Re-center map on replay marker and re-enable auto-follow.
    func recenter() {
        autoFollow = true
    }

    /// Release resources and cancel any in-flight background audio staging when leaving replay view.
    func cleanup() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        replayEngine.cleanup()
    }
}
