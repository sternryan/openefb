//
//  AppState.swift
//  efb-212
//
//  Root state coordinator -- @Observable macro with @MainActor isolation.
//  Injected into view hierarchy via .environment(appState).
//  All sub-state properties organized by concern.
//

import Observation
import CoreLocation
import SwiftData
import os
#if canImport(UIKit)
import UIKit
#endif

/// Lightweight transcript segment for UI display in the live transcription panel.
struct TranscriptDisplayItem: Identifiable, Sendable {
    let id: UUID
    let text: String
    let timestamp: Date
    let isVolatile: Bool
}

@Observable
@MainActor
final class AppState {

    // MARK: - Navigation State

    var selectedTab: AppTab = .map
    var isPresentingAirportInfo: Bool = false
    var selectedAirportID: String?
    var isPresentingLayerControls: Bool = false
    var isPresentingNearestList: Bool = false
    var searchQuery: String = ""

    // MARK: - Map State

    var mapCenter: CLLocationCoordinate2D = .init(latitude: 39.0, longitude: -98.0)  // CONUS center
    var mapZoom: Double = 5.0  // CONUS zoom level
    var mapMode: MapMode = .northUp
    var mapStyle: MapStyle = .vfrSectional
    var visibleLayers: Set<MapLayer> = [.sectional, .airports, .ownship]
    var sectionalOpacity: Double = 0.70  // 70% default per user decision

    // MARK: - Location / Ownship State

    var ownshipPosition: CLLocation?
    var groundSpeed: Double = 0        // knots
    var altitude: Double = 0           // feet MSL
    var verticalSpeed: Double = 0      // feet per minute
    var track: Double = 0              // degrees true
    var gpsAvailable: Bool = false
    var firstLocationReceived: Bool = false  // prevents re-animation after initial GPS fix

    // MARK: - Flight Plan State (for instrument strip DTG/ETE)

    var activeFlightPlan: Bool = false
    var distanceToNext: Double?        // nautical miles
    var estimatedTimeEnroute: TimeInterval?  // seconds
    var directToAirport: Airport?
    var activePlanDeparture: String?     // ICAO of departure for summary card
    var activePlanDestination: String?   // ICAO of destination for summary card
    var activePlanFuelGallons: Double?   // Estimated fuel for summary card

    // MARK: - Profile State

    var activeAircraftProfileID: UUID?
    var activePilotProfileID: UUID?

    // MARK: - Recording State

    var recordingStatus: RecordingStatus = .idle
    var currentFlightPhase: FlightPhaseType = .preflight
    var recordingElapsedTime: TimeInterval = 0
    var recentTranscripts: [TranscriptDisplayItem] = []  // last 5 for live panel
    var audioLevel: Float = -160  // dBFS for level meter
    var isAutoStartEnabled: Bool = true
    var autoStartSpeedThresholdKts: Double = 15.0  // knots, user configurable
    var activeFlightRecordID: UUID?

    // MARK: - Shared Services (set by MapContainerView, used by other tabs)

    var sharedDatabaseService: (any DatabaseServiceProtocol)?
    var sharedMapService: MapService?

    // MARK: - Shared Recording Database

    /// Shared RecordingDatabase instance -- avoids creating new instances per view.
    /// Initialized lazily on first access (e.g., when FlightDetailView appears).
    private(set) var sharedRecordingDatabase: RecordingDatabase?

    private(set) var didRunImportRecovery: Bool = false
    private(set) var hasCompletedInitialImportRecoveryScan: Bool = false
    private(set) var quarantinedFlightIDs: Set<UUID> = []
    private(set) var requiresGlobalFlightQuarantine: Bool = false
    private var activeImportRecoveryTask: Task<StartupRecoveryReport, Never>? = nil
    private var quarantineMutationGeneration: Int = 0
    private var quarantineGenerationByFlight: [UUID: Int] = [:]
    private var quarantineReasonsByFlight: [UUID: String] = [:]
    private var globalRecoveryError: String? = nil
    var importRecoveryError: String? = nil

    private nonisolated let quarantineSnapshotLock = OSAllocatedUnfairLock<(
        hasCompletedInitialScan: Bool,
        requiresGlobal: Bool,
        quarantinedIDs: Set<UUID>
    )>(initialState: (false, false, []))

    func getOrCreateRecordingDatabase() -> RecordingDatabase? {
        if sharedRecordingDatabase == nil {
            sharedRecordingDatabase = try? RecordingDatabase()
        }
        return sharedRecordingDatabase
    }

    private func syncQuarantineSnapshot() {
        let initialDone = hasCompletedInitialImportRecoveryScan
        let global = requiresGlobalFlightQuarantine
        let ids = quarantinedFlightIDs
        quarantineSnapshotLock.withLock { state in
            state.hasCompletedInitialScan = initialDone
            state.requiresGlobal = global
            state.quarantinedIDs = ids
        }
    }

    nonisolated func makePrePromotionQuarantineValidator() -> (@Sendable (UUID) throws -> Void) {
        let lock = quarantineSnapshotLock
        return { flightID in
            let snapshot = lock.withLock { $0 }
            if !snapshot.hasCompletedInitialScan || snapshot.requiresGlobal {
                throw FlightImportError.importsBlockedByGlobalQuarantine("Startup recovery quarantine is active.")
            }
            if snapshot.quarantinedIDs.contains(flightID) {
                throw FlightImportError.flightQuarantined(flightID)
            }
        }
    }

    /// Shareability gate for LocalSyncServer and ShareRecorderHostSheet: permits sharing only after
    /// startup recovery has completed with no global quarantine and no per-flight quarantine.
    nonisolated func makeShareabilityValidator() -> (@Sendable (UUID) async -> Bool) {
        let lock = quarantineSnapshotLock
        return { flightID in
            let snapshot = lock.withLock { $0 }
            return snapshot.hasCompletedInitialScan
                && !snapshot.requiresGlobal
                && !snapshot.quarantinedIDs.contains(flightID)
        }
    }

    /// Atomically verify quarantine state and run the synchronous filesystem replacement inside
    /// `quarantineSnapshotLock`, serializing against concurrent `quarantineFlight` updates.
    nonisolated func makeQuarantineCriticalSection() -> (@Sendable (UUID, () throws -> Void) throws -> Void) {
        let lock = quarantineSnapshotLock
        return { flightID, operation in
            try lock.withLock { snapshot in
                if !snapshot.hasCompletedInitialScan || snapshot.requiresGlobal {
                    throw FlightImportError.importsBlockedByGlobalQuarantine("Startup recovery quarantine is active.")
                }
                if snapshot.quarantinedIDs.contains(flightID) {
                    throw FlightImportError.flightQuarantined(flightID)
                }
                try operation()
            }
        }
    }

    private func refreshImportRecoveryError() {
        var parts: [String] = []
        if let globalRecoveryError, !globalRecoveryError.isEmpty {
            parts.append(globalRecoveryError)
        }
        for key in quarantineReasonsByFlight.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if let reason = quarantineReasonsByFlight[key], !reason.isEmpty {
                parts.append(reason)
            }
        }
        importRecoveryError = parts.isEmpty ? nil : parts.joined(separator: "\n")
        syncQuarantineSnapshot()
    }

    func quarantineFlight(_ flightID: UUID, reason: String) {
        quarantineMutationGeneration += 1
        quarantinedFlightIDs.insert(flightID)
        quarantineGenerationByFlight[flightID] = quarantineMutationGeneration
        quarantineReasonsByFlight[flightID] = reason
        didRunImportRecovery = false
        refreshImportRecoveryError()
    }

    func clearQuarantine(for flightID: UUID) {
        quarantineMutationGeneration += 1
        quarantinedFlightIDs.remove(flightID)
        quarantineGenerationByFlight[flightID] = quarantineMutationGeneration
        quarantineReasonsByFlight.removeValue(forKey: flightID)
        refreshImportRecoveryError()
    }

    func isFlightQuarantined(_ flightID: UUID) -> Bool {
        !hasCompletedInitialImportRecoveryScan
            || requiresGlobalFlightQuarantine
            || quarantinedFlightIDs.contains(flightID)
    }

    /// Reconcile any interrupted bundle imports on launch before displaying flights or starting sync.
    @discardableResult
    func runStartupRecoveryIfNeeded(
        modelContainer: ModelContainer,
        recordingsDirectory: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory(),
        recordingDatabase: RecordingDatabase? = nil,
        removeBackupFile: (@Sendable (URL) throws -> Void)? = nil,
        onJournalProcessed: (@Sendable (UUID) -> Void)? = nil,
        onWaitingForExclusion: (@Sendable (UUID) -> Void)? = nil
    ) async -> StartupRecoveryReport {
        if let existingTask = activeImportRecoveryTask {
            return await existingTask.value
        }
        if didRunImportRecovery {
            return StartupRecoveryReport(
                recoveredFlightIDs: [],
                quarantinedFlightIDs: quarantinedFlightIDs,
                quarantinedReasons: quarantineReasonsByFlight,
                requiresGlobalQuarantine: requiresGlobalFlightQuarantine,
                errors: importRecoveryError.map { [$0] } ?? []
            )
        }

        let scanTask = Task<StartupRecoveryReport, Never> { @MainActor in
            let mutationGenBeforeScan = self.quarantineMutationGeneration

            guard let db = recordingDatabase ?? self.getOrCreateRecordingDatabase() else {
                let msg = "Recording database unavailable during startup recovery."
                self.hasCompletedInitialImportRecoveryScan = true
                self.requiresGlobalFlightQuarantine = true
                self.globalRecoveryError = msg
                self.didRunImportRecovery = false
                self.refreshImportRecoveryError()
                return StartupRecoveryReport(
                    recoveredFlightIDs: [],
                    quarantinedFlightIDs: self.quarantinedFlightIDs,
                    quarantinedReasons: self.quarantineReasonsByFlight,
                    requiresGlobalQuarantine: true,
                    errors: [msg]
                )
            }
            do {
                let report = try await FlightBundleImporter.recoverPendingImports(
                    modelContainer: modelContainer,
                    recordingsDirectory: recordingsDirectory,
                    bundlesDirectory: bundlesDirectory,
                    recordingDatabase: db,
                    removeBackupFile: removeBackupFile,
                    onWaitingForExclusion: onWaitingForExclusion,
                    onJournalProcessed: onJournalProcessed
                )
                self.hasCompletedInitialImportRecoveryScan = true

                // Only apply scan changes to flights whose quarantine state has NOT been modified
                // since this scan began (preserves both concurrent failures and mid-scan clears).
                var reconciledRecovered = Set<UUID>()
                for id in report.recoveredFlightIDs {
                    if (self.quarantineGenerationByFlight[id] ?? 0) <= mutationGenBeforeScan {
                        self.quarantinedFlightIDs.remove(id)
                        self.quarantineGenerationByFlight.removeValue(forKey: id)
                        self.quarantineReasonsByFlight.removeValue(forKey: id)
                        reconciledRecovered.insert(id)
                    }
                }
                for id in report.quarantinedFlightIDs {
                    if (self.quarantineGenerationByFlight[id] ?? 0) <= mutationGenBeforeScan {
                        self.quarantinedFlightIDs.insert(id)
                        self.quarantineReasonsByFlight[id] = report.quarantinedReasons[id] ?? "Recovery failed"
                    }
                }

                self.requiresGlobalFlightQuarantine = report.requiresGlobalQuarantine
                let scanGlobalMessages = report.errors.filter { msg in
                    !report.quarantinedReasons.values.contains(msg)
                }
                var reconciledErrors: [String] = []
                if report.requiresGlobalQuarantine {
                    let fallbackMsg = scanGlobalMessages.isEmpty ? report.errors : scanGlobalMessages
                    self.globalRecoveryError = fallbackMsg.isEmpty ? nil : fallbackMsg.joined(separator: "\n")
                    for msg in fallbackMsg where !reconciledErrors.contains(msg) {
                        reconciledErrors.append(msg)
                    }
                } else {
                    self.globalRecoveryError = nil
                }
                for id in self.quarantinedFlightIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let reason = self.quarantineReasonsByFlight[id] ?? "Recovery failed"
                    if !reconciledErrors.contains(reason) {
                        reconciledErrors.append(reason)
                    }
                }

                self.refreshImportRecoveryError()
                self.didRunImportRecovery =
                    (self.quarantineMutationGeneration == mutationGenBeforeScan)
                    && reconciledErrors.isEmpty
                    && !self.requiresGlobalFlightQuarantine
                    && self.quarantinedFlightIDs.isEmpty
                return StartupRecoveryReport(
                    recoveredFlightIDs: reconciledRecovered,
                    quarantinedFlightIDs: self.quarantinedFlightIDs,
                    quarantinedReasons: self.quarantineReasonsByFlight,
                    requiresGlobalQuarantine: self.requiresGlobalFlightQuarantine,
                    errors: reconciledErrors,
                    cleanupWarnings: report.cleanupWarnings
                )
            } catch {
                self.hasCompletedInitialImportRecoveryScan = true
                self.requiresGlobalFlightQuarantine = true
                self.globalRecoveryError = error.localizedDescription
                self.didRunImportRecovery = false
                self.refreshImportRecoveryError()
                return StartupRecoveryReport(
                    recoveredFlightIDs: [],
                    quarantinedFlightIDs: self.quarantinedFlightIDs,
                    quarantinedReasons: self.quarantineReasonsByFlight,
                    requiresGlobalQuarantine: true,
                    errors: [error.localizedDescription]
                )
            }
        }

        activeImportRecoveryTask = scanTask
        let result = await scanTask.value
        activeImportRecoveryTask = nil
        return result
    }

    // MARK: - Currency Warning State

    /// User dismissed currency warning banner for this session.
    var currencyWarningDismissed: Bool = false

    // MARK: - System State

    var networkAvailable: Bool = false
    var batteryLevel: Double = 1.0
    var powerState: PowerState = .normal

    // MARK: - Init

    static let preferCockpitRecorderKey = "openefb.preferCockpitRecorder"

    static func orderedTabs(isCompactWidth: Bool) -> [AppTab] {
        isCompactWidth
            ? [.recorder, .map, .flights, .logbook, .aircraft, .settings]
            : [.map, .recorder, .flights, .logbook, .aircraft, .settings]
    }

    static func resolveInitialTab(isCompactWidth: Bool, preferRecorderOnCompact: Bool) -> AppTab {
        (isCompactWidth && preferRecorderOnCompact) ? .recorder : .map
    }

    init(isCompactWidth: Bool? = nil, defaults: UserDefaults = .standard) {
        let preferRecorder = defaults.object(forKey: Self.preferCockpitRecorderKey) as? Bool ?? true
        let resolvedCompact: Bool
        if let isCompactWidth {
            resolvedCompact = isCompactWidth
        } else {
            #if canImport(UIKit)
            resolvedCompact = UIDevice.current.userInterfaceIdiom == .phone
            #else
            resolvedCompact = false
            #endif
        }
        selectedTab = Self.resolveInitialTab(isCompactWidth: resolvedCompact, preferRecorderOnCompact: preferRecorder)
    }
}
