//
//  RecorderSyncSheet.swift
//  efb-212
//
//  iPad sheet to discover nearby Cockpit Recorders via Bonjour (_openefb-rec._tcp)
//  or manual URL, pair using the session pairing key, pull sealed flight bundles over
//  resumable HTTP Range transfer (preserving scoped P2P NWEndpoint for AWDL/IPv6),
//  and import them into OpenEFB.
//

import Observation
import SwiftData
import SwiftUI

@Observable
@MainActor
final class RecorderSyncController {
    var selectedPeer: LocalSyncPeer?
    var manualAddress: String = ""
    var pin: String = ""
    private(set) var activeTarget: LocalSyncTarget?
    private(set) var activePIN: String?
    private(set) var remoteBundles: [LocalSyncBundleSummary] = []
    private(set) var isLoadingBundles: Bool = false
    private(set) var importingSessionID: String?
    private(set) var progressFraction: Double = 0
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    private let client: LocalSyncClient
    private var connectionGeneration: Int = 0

    init(client: LocalSyncClient = LocalSyncClient()) {
        self.client = client
    }

    func resolveTarget() throws -> LocalSyncTarget {
        let trimmedManual = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedManual.isEmpty {
            if let hostEndpoint = LocalSyncSecurity.parseHostPortEndpoint(trimmedManual) {
                return .endpoint(hostEndpoint)
            } else if let url = URL(string: trimmedManual), url.scheme?.lowercased() == "https" {
                return .url(url)
            } else {
                throw LocalSyncError.invalidEndpoint("Enter host:port (e.g. 192.168.1.50:8444) or https:// URL.")
            }
        } else if let directURL = selectedPeer?.directURL {
            return .url(directURL)
        } else if let endpoint = selectedPeer?.endpoint {
            return .endpoint(endpoint)
        } else {
            throw LocalSyncError.invalidEndpoint("Select a recorder or enter host:port.")
        }
    }

    func connectAndListBundles() async {
        guard importingSessionID == nil else { return }
        connectionGeneration += 1
        let generation = connectionGeneration

        // Clear any previously paired target & rows immediately so failed or in-flight
        // reconnects can never pair stale rows with a different recorder target.
        activeTarget = nil
        activePIN = nil
        remoteBundles = []
        isLoadingBundles = true
        errorMessage = nil
        statusMessage = nil
        defer {
            if generation == connectionGeneration {
                isLoadingBundles = false
            }
        }

        do {
            let target = try resolveTarget()
            let candidatePIN = pin
            _ = try await client.checkHealth(target: target, pin: candidatePIN)
            let bundles = try await client.listBundles(target: target, pin: candidatePIN)
            guard generation == connectionGeneration else { return }

            activeTarget = target
            activePIN = candidatePIN
            remoteBundles = bundles
            statusMessage = "Connected (\(bundles.count) sealed flights available)."
        } catch {
            guard generation == connectionGeneration else { return }
            activeTarget = nil
            activePIN = nil
            remoteBundles = []
            errorMessage = error.localizedDescription
        }
    }

    func importRemoteBundle(
        _ bundle: LocalSyncBundleSummary,
        modelContext: ModelContext,
        appState: AppState,
        bundlesRoot: URL = FlightBundleReader.defaultBundlesDirectory(),
        recordingsDirectory: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        recordingDatabase: RecordingDatabase? = nil,
        beforeSwiftDataSave: (@MainActor () throws -> Void)? = nil,
        beforeRollbackRestore: (@Sendable () throws -> Void)? = nil,
        beforeBundleReplace: (@Sendable () async throws -> Void)? = nil
    ) async {
        guard importingSessionID == nil,
              !isLoadingBundles,
              let target = activeTarget,
              let pairedPIN = activePIN else { return }
        guard let db = recordingDatabase ?? appState.getOrCreateRecordingDatabase() else {
            errorMessage = "Recording database is unavailable."
            return
        }

        importingSessionID = bundle.sessionID
        progressFraction = 0
        errorMessage = nil
        statusMessage = "Checking recovery state…"
        defer { importingSessionID = nil }

        await appState.runStartupRecoveryIfNeeded(
            modelContainer: modelContext.container,
            recordingsDirectory: recordingsDirectory,
            bundlesDirectory: bundlesRoot,
            recordingDatabase: db
        )
        guard appState.hasCompletedInitialImportRecoveryScan && !appState.requiresGlobalFlightQuarantine else {
            errorMessage = FlightImportError.importsBlockedByGlobalQuarantine(
                appState.importRecoveryError ?? "Startup recovery quarantine is active."
            ).localizedDescription
            return
        }
        guard !appState.isFlightQuarantined(bundle.flightID) else {
            errorMessage = FlightImportError.flightQuarantined(bundle.flightID).localizedDescription
            return
        }

        statusMessage = "Downloading \(bundle.sessionID)…"

        do {
            let destDir = bundlesRoot.appendingPathComponent(bundle.sessionID, isDirectory: true)

            let validator = appState.makePrePromotionQuarantineValidator()
            let downloaded = try await client.downloadBundleForImport(
                sessionID: bundle.sessionID,
                target: target,
                pin: pairedPIN,
                into: destDir,
                expectedFlightID: bundle.flightID,
                validateFlightAllowed: validator
            ) { progress in
                let fraction = progress.totalBytes > 0
                    ? Double(progress.bytesTransferred) / Double(progress.totalBytes)
                    : 1.0
                Task { @MainActor in
                    self.progressFraction = min(1.0, max(0.0, fraction))
                }
            }
            defer {
                try? FileManager.default.removeItem(at: downloaded.immutableImportCopyURL)
            }

            statusMessage = "Stitching audio & importing track…"
            let criticalSection = appState.makeQuarantineCriticalSection()
            let imported = try await FlightBundleImporter.importBundle(
                from: downloaded.immutableImportCopyURL,
                modelContext: modelContext,
                recordingDatabase: db,
                recordingsDirectory: recordingsDirectory,
                promoteBundleTo: downloaded.promotedBundleURL,
                quarantineCriticalSection: criticalSection,
                beforeSwiftDataSave: beforeSwiftDataSave,
                beforeRollbackRestore: beforeRollbackRestore,
                beforeBundleReplace: beforeBundleReplace,
                onCommitted: { committedID in
                    await MainActor.run {
                        appState.clearQuarantine(for: committedID)
                    }
                },
                onRollbackFailed: { failedID, reason in
                    await MainActor.run {
                        appState.quarantineFlight(failedID, reason: reason)
                    }
                }
            )
            statusMessage = "Imported \(imported.sessionID) (\(imported.trackPointCount) track points)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct RecorderSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(AppState.self) private var appState

    @State private var browser = LocalSyncBrowser()
    @State private var controller = RecorderSyncController()

    var body: some View {
        NavigationStack {
            Form {
                Section("Discovered Recorders") {
                    if browser.peers.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Searching local peer-to-peer Wi-Fi…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(browser.peers) { peer in
                            Button {
                                controller.selectedPeer = peer
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name)
                                            .font(.headline)
                                        Text("\(peer.bundleCount) sealed flight bundles")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if controller.selectedPeer?.id == peer.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                            .tint(.primary)
                        }
                    }
                }

                Section("Manual Recorder URL (Optional)") {
                    TextField("192.168.1.50:8444", text: $controller.manualAddress)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("Session Pairing Key") {
                    TextField("Paste session pairing key", text: $controller.pin)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())

                    Button {
                        Task { await controller.connectAndListBundles() }
                    } label: {
                        HStack {
                            Spacer()
                            if controller.isLoadingBundles {
                                ProgressView()
                            } else {
                                Label("Connect & List Flights", systemImage: "antenna.radiowaves.left.and.right")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(
                        LocalSyncSecurity.normalizePairingSecret(controller.pin).count < 8
                            || controller.isLoadingBundles
                            || controller.importingSessionID != nil
                            || (controller.selectedPeer == nil && controller.manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    )
                }

                if !controller.remoteBundles.isEmpty {
                    Section("Available Flight Bundles") {
                        ForEach(controller.remoteBundles) { bundle in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bundle.aircraftTail ?? bundle.sessionID)
                                            .font(.headline)
                                        Text("\(bundle.sessionID) • \(bundle.chunkCount) chunks • \(ByteCountFormatter.string(fromByteCount: bundle.totalBytes, countStyle: .file))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Import") {
                                        Task {
                                            await controller.importRemoteBundle(
                                                bundle,
                                                modelContext: modelContext,
                                                appState: appState
                                            )
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(
                                        controller.importingSessionID != nil
                                            || controller.isLoadingBundles
                                            || controller.activeTarget == nil
                                            || appState.isFlightQuarantined(bundle.flightID)
                                    )
                                }

                                if controller.importingSessionID == bundle.sessionID {
                                    ProgressView(value: controller.progressFraction)
                                }
                            }
                        }
                    }
                }

                if let statusMessage = controller.statusMessage {
                    Section("Status") {
                        Text(statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                }

                if let errorMessage = controller.errorMessage {
                    Section("Error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Sync from Recorder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear { browser.start() }
            .onDisappear { browser.stop() }
        }
    }
}
