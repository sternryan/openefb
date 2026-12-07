//
//  ABComparisonSheet.swift
//  efb-212
//
//  Side-by-side post-flight comparison sheet between Pipeline A (On-Device)
//  and Pipeline B (External STT + same Diarization/Scorer). Saves results
//  non-destructively in `ab_comparison_runs`.
//

import SwiftUI

struct ABComparisonSheet: View {
    let flightRecord: SchemaV1.FlightRecord
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var runA: ABComparisonRunRecord?
    @State private var runB: ABComparisonRunRecord?
    @State private var runningKind: ABPipelineKind?
    @State private var progress: Double = 0
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var externalConfig = ExternalTranscriptionConfig()

    private let settingsStore = ExternalTranscriptionSettingsStore()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    controlsSection

                    if let runningKind {
                        ProgressView(value: progress) {
                            Text("Running \(runningKind.displayTitle)…")
                                .font(.caption)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    sideBySideSummarySection
                    sideBySideTranscriptSection
                }
                .padding()
            }
            .navigationTitle("A/B Pipeline Comparison")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                externalConfig = settingsStore.loadConfig()
                loadExistingRuns()
            }
            .onChange(of: appState.isFlightQuarantined(flightRecord.id)) { _, quarantined in
                if quarantined {
                    activeTask?.cancel()
                    activeTask = nil
                    runningKind = nil
                    errorMessage = "Comparison stopped because recovery quarantine became active."
                }
            }
            .onDisappear {
                activeTask?.cancel()
                activeTask = nil
            }
        }
    }

    @ViewBuilder
    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    startComparison([.onDevice])
                } label: {
                    Label("Run On-Device (A)", systemImage: "cpu")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(runningKind != nil || appState.isFlightQuarantined(flightRecord.id))

                Button {
                    startComparison([.externalSTT])
                } label: {
                    Label("Run External STT (B)", systemImage: "network")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(
                    runningKind != nil
                        || !externalConfig.isReadyForTranscription
                        || appState.isFlightQuarantined(flightRecord.id)
                )
            }

            Button {
                startComparison([.onDevice, .externalSTT])
            } label: {
                Label("Run Both (A & B)", systemImage: "arrow.left.arrow.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                runningKind != nil
                    || !externalConfig.isReadyForTranscription
                    || appState.isFlightQuarantined(flightRecord.id)
            )

            if !externalConfig.isReadyForTranscription {
                Text("Enable External STT and configure Base URL + Model ID in Settings to run Pipeline B.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var sideBySideSummarySection: some View {
        HStack(alignment: .top, spacing: 12) {
            pipelineSummaryCard(title: "Pipeline A (On-Device)", record: runA)
            pipelineSummaryCard(title: "Pipeline B (External)", record: runB)
        }
    }

    @ViewBuilder
    private func pipelineSummaryCard(title: String, record: ABComparisonRunRecord?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.bold())

            if let record {
                let score = record.decodedRadioScore()
                let segs = record.decodedSegments()
                Text(record.modelID)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                LabeledContent("Latency") {
                    Text(String(format: "%.2fs", record.processingSeconds))
                        .font(.caption.monospacedDigit())
                }
                LabeledContent("Segments") {
                    Text("\(segs.count)")
                        .font(.caption.monospacedDigit())
                }
                LabeledContent("Overall") {
                    Text(score?.overallScore.map { "\(Int($0.rounded())) / 100" } ?? "—")
                        .font(.caption.bold().monospacedDigit())
                }
                LabeledContent("Readback") {
                    Text(score?.readbackAccuracyScore.map { "\(Int($0.rounded()))" } ?? "—")
                        .font(.caption.monospacedDigit())
                }
                if let score {
                    Text("Speakers: \(score.pilotSegmentCount) pilot · \(score.atcSegmentCount) ATC")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Not run yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary))
    }

    @ViewBuilder
    private var sideBySideTranscriptSection: some View {
        let segsA = runA?.decodedSegments() ?? []
        let segsB = runB?.decodedSegments() ?? []
        if !segsA.isEmpty || !segsB.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Transcripts")
                    .font(.headline)

                HStack(alignment: .top, spacing: 12) {
                    transcriptColumn(title: "On-Device (A)", segments: segsA)
                    transcriptColumn(title: "External (B)", segments: segsB)
                }
            }
        }
    }

    @ViewBuilder
    private func transcriptColumn(title: String, segments: [TranscriptSegmentRecord]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            if segments.isEmpty {
                Text("—")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(segments, id: \.id) { seg in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text((seg.speaker ?? "unknown").uppercased())
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1fs", seg.audioStartTime))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(seg.text)
                            .font(.caption)
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.background))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func loadExistingRuns() {
        guard let db = appState.getOrCreateRecordingDatabase(),
              let runs = try? db.abComparisonRuns(forFlight: flightRecord.id) else {
            return
        }
        runA = runs.first { $0.pipelineID == ABPipelineKind.onDevice.rawValue }
        runB = runs.first { $0.pipelineID == ABPipelineKind.externalSTT.rawValue }
    }

    private func startComparison(_ kinds: [ABPipelineKind]) {
        activeTask?.cancel()
        activeTask = Task {
            await executeComparison(kinds)
        }
    }

    private func executeComparison(_ kinds: [ABPipelineKind]) async {
        guard !appState.isFlightQuarantined(flightRecord.id) else {
            errorMessage = "Comparison is blocked while recovery quarantine is active."
            return
        }
        guard let db = appState.getOrCreateRecordingDatabase() else {
            errorMessage = "Recording database is unavailable."
            return
        }

        errorMessage = nil
        defer {
            runningKind = nil
            activeTask = nil
        }

        let trustedAudio = ReplayViewModel.resolveTrustedAudioURL(storedPath: flightRecord.audioFileURL)

        for kind in kinds {
            guard !Task.isCancelled else { return }
            runningKind = kind
            progress = 0
            do {
                let transcriber: any ChunkAudioTranscriber
                let modelID: String
                switch kind {
                case .onDevice:
                    transcriber = AppleOnDeviceChunkTranscriber()
                    modelID = "apple-on-device"
                case .externalSTT:
                    let client = try settingsStore.buildClient()
                    transcriber = client
                    modelID = client.modelID
                }

                let saved = try await ABComparisonRunner.run(
                    flightID: flightRecord.id,
                    startedAt: flightRecord.startDate,
                    fallbackAudioURL: trustedAudio,
                    trustedAudioRoot: FlightBundleImporter.defaultRecordingsDirectory(),
                    ownAircraftTail: flightRecord.aircraftProfileID,
                    pipelineKind: kind,
                    modelID: modelID,
                    recordingDB: db,
                    chunkTranscriber: transcriber,
                    commitCriticalSection: appState.makeQuarantineCriticalSection(),
                    onProgress: { frac in
                        Task { @MainActor in progress = frac }
                    }
                )
                switch kind {
                case .onDevice:
                    runA = saved
                case .externalSTT:
                    runB = saved
                }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
    }
}
