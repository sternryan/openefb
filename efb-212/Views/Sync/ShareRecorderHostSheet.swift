//
//  ShareRecorderHostSheet.swift
//  efb-212
//
//  iPhone host sheet enabling encrypted TLS-PSK P2P Wi-Fi sync to iPad (_openefb-rec._tcp)
//  with an ephemeral 128-bit pairing key, plus .openefb AirDrop/Files export fallback.
//

import CoreTransferable
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

nonisolated struct ShareableOpenEFBPackage: Transferable, Sendable {
    let flightID: UUID
    let url: URL
    let validateShareable: @Sendable (UUID) throws -> Void

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(
            exportedContentType: UTType(filenameExtension: "openefb") ?? .folder
        ) { item in
            try item.validateShareable(item.flightID)
            return SentTransferredFile(item.url)
        }
    }
}

struct ShareRecorderHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext

    let bundles: [SavedBundleSummary]

    @State private var server: LocalSyncServer?
    @State private var isHosting: Bool = false
    @State private var listeningPort: UInt16 = 0
    @State private var pairingSecret: String = ""
    @State private var copiedKey: Bool = false
    @State private var activeTransfers: Int = 0
    @State private var exportedPackage: VerifiedExportedPackage?
    @State private var exportTask: Task<Void, Never>?
    @State private var isExportingPackage: Bool = false
    @State private var isSheetDismissed: Bool = false
    @State private var hostStartGeneration: UInt64 = 0
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if !appState.hasCompletedInitialImportRecoveryScan {
                    Section("Recovery Check") {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Verifying saved bundles before sharing...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if appState.requiresGlobalFlightQuarantine {
                    Section("Sharing Locked") {
                        Text(appState.importRecoveryError ?? "Startup recovery quarantined sharing to protect flight integrity.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Encrypted Peer-to-Peer Sync") {
                    Toggle("Enable Recorder Share Host", isOn: Binding(
                        get: { isHosting },
                        set: { newValue in
                            Task {
                                if newValue {
                                    await startHost()
                                } else {
                                    await stopHost()
                                }
                            }
                        }
                    ))
                    .disabled(!appState.hasCompletedInitialImportRecoveryScan || appState.requiresGlobalFlightQuarantine)

                    if isHosting {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Session Pairing Key (128-bit TLS-PSK)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(pairingSecret)
                                .font(.footnote.monospaced().bold())
                                .textSelection(.enabled)
                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.setItems(
                                    [[UIPasteboard.typeAutomatic: pairingSecret]],
                                    options: [
                                        .localOnly: true,
                                        .expirationDate: Date().addingTimeInterval(300)
                                    ]
                                )
                                #endif
                                copiedKey = true
                            } label: {
                                Label(copiedKey ? "Copied to Clipboard" : "Copy Pairing Key", systemImage: copiedKey ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                        }

                        HStack {
                            Text("Service Port")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(listeningPort)")
                                .font(.subheadline.monospacedDigit())
                        }

                        HStack {
                            Text("Active Connections")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(activeTransfers)")
                                .font(.subheadline.monospacedDigit())
                        }
                    }
                }

                Section("AirDrop / Files Fallback (.openefb)") {
                    let shareableBundles = bundles.filter {
                        $0.sealed
                            && appState.hasCompletedInitialImportRecoveryScan
                            && !appState.isFlightQuarantined($0.flightID)
                    }
                    if shareableBundles.isEmpty {
                        Text(appState.hasCompletedInitialImportRecoveryScan
                             ? "No verified unquarantined sealed bundles available to share."
                             : "Verifying bundle recovery state...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(shareableBundles) { bundle in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bundle.sessionID)
                                        .font(.subheadline.monospaced())
                                    Text("\(bundle.chunkCount) chunks • \(ByteCountFormatter.string(fromByteCount: bundle.totalBytes, countStyle: .file))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Prepare .openefb") {
                                    exportPackage(bundle)
                                }
                                .buttonStyle(.bordered)
                                .disabled(isExportingPackage)
                            }
                        }

                        if let pkg = exportedPackage,
                           appState.hasCompletedInitialImportRecoveryScan,
                           !appState.isFlightQuarantined(pkg.flightID) {
                            let shareItem = ShareableOpenEFBPackage(
                                flightID: pkg.flightID,
                                url: pkg.url,
                                validateShareable: appState.makePrePromotionQuarantineValidator()
                            )
                            ShareLink(
                                item: shareItem,
                                preview: SharePreview(pkg.url.lastPathComponent)
                            ) {
                                Label("Share \(pkg.url.lastPathComponent) via AirDrop", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }

                if let errorMessage {
                    Section("Error") {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Share to iPad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: appState.quarantinedFlightIDs) { _, _ in
                invalidateQuarantinedExport()
            }
            .onChange(of: appState.requiresGlobalFlightQuarantine) { _, isGlobalQuarantine in
                invalidateQuarantinedExport()
                if isGlobalQuarantine {
                    Task { await stopHost() }
                }
            }
            .task {
                isSheetDismissed = false
                await appState.runStartupRecoveryIfNeeded(modelContainer: modelContext.container)
                if server == nil {
                    server = LocalSyncServer(isFlightShareable: appState.makeShareabilityValidator())
                }
                if !appState.requiresGlobalFlightQuarantine && !isSheetDismissed {
                    await startHost()
                }
                while !Task.isCancelled && isHosting && !isSheetDismissed {
                    if let activeServer = server {
                        activeTransfers = await activeServer.activeTransferCount
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            .onDisappear {
                isSheetDismissed = true
                hostStartGeneration &+= 1
                exportTask?.cancel()
                exportTask = nil
                removeExportedPackage()
                let activeServer = server
                Task { await activeServer?.stop() }
            }
        }
    }

    private func removeExportedPackage() {
        if let pkg = exportedPackage {
            try? FileManager.default.removeItem(at: pkg.cleanupRootURL)
            exportedPackage = nil
        }
    }

    private func invalidateQuarantinedExport() {
        if let pkg = exportedPackage, appState.isFlightQuarantined(pkg.flightID) {
            removeExportedPackage()
        }
    }

    private func startHost() async {
        hostStartGeneration &+= 1
        let generation = hostStartGeneration
        errorMessage = nil
        copiedKey = false
        await appState.runStartupRecoveryIfNeeded(modelContainer: modelContext.container)
        guard generation == hostStartGeneration && !isSheetDismissed else { return }
        guard !appState.requiresGlobalFlightQuarantine else {
            isHosting = false
            errorMessage = appState.importRecoveryError ?? "Startup recovery quarantine blocks sharing."
            return
        }
        let targetServer = server ?? LocalSyncServer(isFlightShareable: appState.makeShareabilityValidator())
        server = targetServer
        do {
            let port = try await targetServer.start(port: 0)
            guard generation == hostStartGeneration && !isSheetDismissed && !appState.requiresGlobalFlightQuarantine else {
                await targetServer.stop()
                if generation == hostStartGeneration {
                    isHosting = false
                    listeningPort = 0
                    pairingSecret = ""
                    if appState.requiresGlobalFlightQuarantine {
                        errorMessage = appState.importRecoveryError ?? "Startup recovery quarantine blocks sharing."
                    }
                }
                return
            }
            let pin = await targetServer.currentPIN
            guard generation == hostStartGeneration && !isSheetDismissed && !appState.requiresGlobalFlightQuarantine else {
                await targetServer.stop()
                if generation == hostStartGeneration {
                    isHosting = false
                    listeningPort = 0
                    pairingSecret = ""
                    if appState.requiresGlobalFlightQuarantine {
                        errorMessage = appState.importRecoveryError ?? "Startup recovery quarantine blocks sharing."
                    }
                }
                return
            }
            pairingSecret = pin
            listeningPort = port
            isHosting = true
        } catch {
            if generation == hostStartGeneration {
                isHosting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stopHost() async {
        hostStartGeneration &+= 1
        await server?.stop()
        isHosting = false
        listeningPort = 0
        pairingSecret = ""
        activeTransfers = 0
    }

    private func exportPackage(_ bundle: SavedBundleSummary) {
        errorMessage = nil
        exportTask?.cancel()
        exportTask = nil
        removeExportedPackage()
        isExportingPackage = true
        let validator = appState.makePrePromotionQuarantineValidator()
        exportTask = Task {
            defer { isExportingPackage = false }
            await appState.runStartupRecoveryIfNeeded(modelContainer: modelContext.container)
            guard !Task.isCancelled && !isSheetDismissed else { return }
            do {
                let exportRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OpenEFBExports", isDirectory: true)
                let verified = try await OpenEFBPackageExporter.exportVerifiedPackage(
                    bundleURL: bundle.bundleURL,
                    toDirectory: exportRoot,
                    expectedFlightID: bundle.flightID,
                    expectedSessionID: bundle.sessionID,
                    validateFlightAllowed: validator
                )
                guard !Task.isCancelled && !isSheetDismissed else {
                    try? FileManager.default.removeItem(at: verified.cleanupRootURL)
                    return
                }
                if !appState.isFlightQuarantined(verified.flightID) {
                    exportedPackage = verified
                } else {
                    try? FileManager.default.removeItem(at: verified.cleanupRootURL)
                    errorMessage = FlightImportError.flightQuarantined(verified.flightID).localizedDescription
                }
            } catch is CancellationError {
                // Sheet dismissed or superseded by newer export preparation
            } catch {
                if !isSheetDismissed {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
