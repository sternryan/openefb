//
//  FlightDetailView.swift
//  efb-212
//
//  Flight recording detail view with AI Debrief button and availability check.
//  Uses shared RecordingDatabase from AppState (not per-view instance).
//  Prewarms LanguageModelSession on appear, discards on disappear.
//

import SwiftUI
import SwiftData

struct FlightDetailView: View {
    let flightRecord: SchemaV1.FlightRecord
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @State private var debriefEngine = DebriefEngine()
    @State private var radioScore: RadioScoreRecord?
    @State private var isRunningAnalysis = false
    @State private var analysisProgress: Double = 0
    @State private var analysisStatusNote: String?
    @State private var analysisError: String?
    @State private var analysisTask: Task<Void, Never>?
    @State private var showingABComparison = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // MARK: - Flight Info Section
                flightInfoSection

                Divider()

                // MARK: - Recording Stats
                recordingStatsSection

                Divider()

                // MARK: - Track Replay Section
                replaySection

                Divider()

                // MARK: - Post-Flight Analysis & Radio Score
                postFlightAnalysisSection

                Divider()

                // MARK: - AI Debrief Section
                debriefSection
            }
            .padding()
        }
        .navigationTitle("Flight Details")
        .onAppear {
            loadSavedRadioScore()
            debriefEngine.checkAvailability()
            if debriefEngine.availabilityStatus == .available {
                debriefEngine.prewarm()
            }
        }
        .onChange(of: appState.isFlightQuarantined(flightRecord.id)) { _, isQuarantined in
            if isQuarantined {
                let wasRunning = isRunningAnalysis
                analysisTask?.cancel()
                analysisTask = nil
                if wasRunning {
                    analysisError = "Analysis cancelled because recovery quarantine became active."
                }
            }
        }
        .onDisappear {
            analysisTask?.cancel()
            analysisTask = nil
            debriefEngine.discard()
        }
    }

    // MARK: - Flight Info

    @ViewBuilder
    private var flightInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Flight Info", systemImage: "airplane")
                .font(.headline)

            LabeledContent("Date", value: Self.dateFormatter.string(from: flightRecord.startDate))

            HStack {
                VStack(alignment: .leading) {
                    Text("From")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(flightRecord.departureICAO ?? "---")
                        .font(.title3.bold())
                    if let name = flightRecord.departureName {
                        Text(name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)

                VStack(alignment: .leading) {
                    Text("To")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(flightRecord.arrivalICAO ?? "---")
                        .font(.title3.bold())
                    if let name = flightRecord.arrivalName {
                        Text(name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()
            }

            LabeledContent("Duration", value: LogbookViewModel.formatDurationHM(flightRecord.durationSeconds))
        }
    }

    // MARK: - Recording Stats

    @ViewBuilder
    private var recordingStatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Recording Data", systemImage: "waveform")
                .font(.headline)

            LabeledContent("Track Points", value: "\(flightRecord.trackPointCount)")
            LabeledContent("Transcript Segments", value: "\(flightRecord.transcriptSegmentCount)")
            LabeledContent("Audio Quality", value: flightRecord.audioQuality.capitalized)
        }
    }

    // MARK: - Replay Section

    static func canOpenReplay(
        for record: SchemaV1.FlightRecord,
        recordingStatus: RecordingStatus,
        isQuarantined: Bool
    ) -> Bool {
        guard recordingStatus == .idle, !isQuarantined else { return false }
        return record.trackPointCount > 0
            || record.transcriptSegmentCount > 0
            || record.audioFileURL != nil
    }

    @ViewBuilder
    private var replaySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Track Replay", systemImage: "play.circle")
                .font(.headline)

            if appState.recordingStatus != .idle {
                // Recording is active -- disable replay
                Label("Stop the current recording to replay a flight", systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if Self.canOpenReplay(
                for: flightRecord,
                recordingStatus: appState.recordingStatus,
                isQuarantined: appState.isFlightQuarantined(flightRecord.id)
            ) {
                NavigationLink {
                    ReplayView(flightRecord: flightRecord)
                } label: {
                    HStack {
                        Image(systemName: "play.circle")
                            .font(.title3)
                        Text("Replay Flight")
                            .font(.body.bold())
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.orange.opacity(0.1))
                    )
                }
                .buttonStyle(.plain)
            } else {
                Label("No track, transcript, or audio data available for replay", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Post-Flight Analysis & Radio Score

    @ViewBuilder
    private var postFlightAnalysisSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Post-Flight Analysis & Radio Score", systemImage: "waveform.and.magnifyingglass")
                .font(.headline)

            if let score = radioScore {
                HStack {
                    Text("Overall Radio Score")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(score.overallScore.map { "\(Int($0.rounded())) / 100" } ?? "—")
                        .font(.title3.bold().monospacedDigit())
                }

                HStack(spacing: 12) {
                    scoreMetricCard(title: "Brevity", value: score.brevityScore)
                    scoreMetricCard(title: "Phraseology", value: score.phraseologyScore)
                    scoreMetricCard(title: "Readback", value: score.readbackScore)
                    scoreMetricCard(title: "Latency", value: score.responseLatencyScore)
                }

                Text("Speakers: \(score.pilotSegmentCount) pilot, \(score.atcSegmentCount) ATC (\(score.diarizationProvider))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Run offline on-device transcription, speaker diarization attribution, and radio technique scoring.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isRunningAnalysis {
                ProgressView(value: analysisProgress) {
                    Text("Analyzing flight audio…")
                        .font(.caption)
                }
            }

            if let note = analysisStatusNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = analysisError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                analysisTask?.cancel()
                analysisTask = Task { await runOnDevicePostFlightAnalysis() }
            } label: {
                Label(radioScore == nil ? "Run On-Device Analysis" : "Re-run On-Device Analysis", systemImage: "cpu")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                isRunningAnalysis
                    || appState.recordingStatus != .idle
                    || appState.isFlightQuarantined(flightRecord.id)
            )

            Button {
                showingABComparison = true
            } label: {
                Label("Compare Pipelines (A/B)", systemImage: "arrow.left.arrow.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(appState.recordingStatus != .idle || appState.isFlightQuarantined(flightRecord.id))
            .sheet(isPresented: $showingABComparison) {
                ABComparisonSheet(flightRecord: flightRecord)
            }
        }
    }

    @ViewBuilder
    private func scoreMetricCard(title: String, value: Double?) -> some View {
        VStack(spacing: 4) {
            Text(value.map { "\(Int($0.rounded()))" } ?? "—")
                .font(.subheadline.bold().monospacedDigit())
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
    }

    @MainActor
    static func reconcilePersistedFlightMetadata(
        for flightRecord: SchemaV1.FlightRecord,
        recordingDB: RecordingDatabase,
        modelContext: ModelContext? = nil
    ) -> RadioScoreRecord? {
        guard let snapshot = try? recordingDB.flightMetadataSnapshot(forFlight: flightRecord.id) else {
            return nil
        }
        if flightRecord.transcriptSegmentCount != snapshot.transcriptSegmentCount {
            flightRecord.transcriptSegmentCount = snapshot.transcriptSegmentCount
            try? modelContext?.save()
        }
        return snapshot.latestRadioScore
    }

    private func loadSavedRadioScore() {
        guard let db = appState.getOrCreateRecordingDatabase() else { return }
        radioScore = Self.reconcilePersistedFlightMetadata(
            for: flightRecord,
            recordingDB: db,
            modelContext: modelContext
        )
    }

    private func runOnDevicePostFlightAnalysis() async {
        guard !appState.isFlightQuarantined(flightRecord.id) else {
            analysisError = "Analysis is blocked while recovery quarantine is active."
            return
        }
        guard let db = appState.getOrCreateRecordingDatabase() else {
            analysisError = "Recording database is unavailable."
            return
        }

        isRunningAnalysis = true
        analysisProgress = 0
        analysisError = nil
        analysisStatusNote = nil
        defer {
            isRunningAnalysis = false
            analysisTask = nil
        }

        do {
            let trustedAudio = ReplayViewModel.resolveTrustedAudioURL(storedPath: flightRecord.audioFileURL)
            let result = try await PostFlightPipeline.runForFlight(
                flightID: flightRecord.id,
                startedAt: flightRecord.startDate,
                fallbackAudioURL: trustedAudio,
                trustedAudioRoot: FlightBundleImporter.defaultRecordingsDirectory(),
                ownAircraftTail: flightRecord.aircraftProfileID,
                recordingDB: db,
                commitCriticalSection: appState.makeQuarantineCriticalSection(),
                onProgress: { frac in
                    Task { @MainActor in analysisProgress = frac }
                }
            )

            // PostFlightPipeline.runForFlight already committed the replacement transcript to GRDB;
            // persist the matching SwiftData segment count even if the user navigated away right after commit.
            flightRecord.transcriptSegmentCount = result.persistedSegmentCount
            var metadataSaveWarning: String?
            do {
                try modelContext.save()
            } catch {
                metadataSaveWarning = "Flight summary metadata update failed: \(error.localizedDescription)"
            }
            guard !Task.isCancelled && !appState.isFlightQuarantined(flightRecord.id) else {
                if appState.isFlightQuarantined(flightRecord.id) {
                    analysisError = "Analysis cancelled because recovery quarantine became active."
                }
                return
            }
            radioScore = result.radioScoreRecord
            if result.usedDiarizationFallback {
                if let reason = result.diarizationFallbackReason, !reason.isEmpty {
                    analysisStatusNote = "Completed using text-based speaker attribution (\(reason))."
                } else {
                    analysisStatusNote = "Completed using text-based speaker attribution."
                }
            } else {
                analysisStatusNote = "Completed on-device analysis (\(result.segments.count) segments)."
            }
            if let metadataSaveWarning {
                analysisError = metadataSaveWarning
            }
        } catch is CancellationError {
            if appState.isFlightQuarantined(flightRecord.id) {
                analysisError = "Analysis cancelled because recovery quarantine became active."
            }
        } catch {
            analysisError = error.localizedDescription
        }
    }

    // MARK: - Debrief Section

    @ViewBuilder
    private var debriefSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("AI Debrief", systemImage: "brain.head.profile")
                .font(.headline)

            switch debriefEngine.availabilityStatus {
            case .available:
                if let recordingDB = appState.getOrCreateRecordingDatabase() {
                    let metadata = buildMetadata()

                    NavigationLink {
                        DebriefView(
                            debriefEngine: debriefEngine,
                            flightID: flightRecord.id,
                            recordingDB: recordingDB,
                            metadata: metadata
                        )
                    } label: {
                        HStack {
                            Image(systemName: flightRecord.hasDebrief ? "brain" : "sparkles")
                                .font(.title3)
                            Text(flightRecord.hasDebrief ? "View Debrief" : "Generate Debrief")
                                .font(.body.bold())
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(flightRecord.hasDebrief ? Color.blue.opacity(0.1) : Color.purple.opacity(0.1))
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    // RecordingDatabase initialization failed
                    Label("Recording database unavailable", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }

            case .unavailable(let reason):
                unavailableContent(reason: reason)

            case .unknown:
                ProgressView("Checking AI availability...")
            }
        }
    }

    // MARK: - Unavailable Content

    @ViewBuilder
    private func unavailableContent(reason: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "apple.intelligence")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("AI Debrief requires Apple Intelligence.")
                .font(.headline)
            Text("You can still review your flight track, transcript, and logbook entry.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if reason.contains("not enabled") {
                Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.quaternary)
        )
    }

    // MARK: - Helpers

    private func buildMetadata() -> FlightMetadata {
        FlightMetadata(
            aircraftType: nil,  // Could look up from profile if needed
            pilotName: nil,
            departureICAO: flightRecord.departureICAO,
            arrivalICAO: flightRecord.arrivalICAO,
            date: flightRecord.startDate,
            durationSeconds: flightRecord.durationSeconds
        )
    }
}
