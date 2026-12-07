//
//  CockpitRecorderView.swift
//  efb-212
//
//  Low-power iPhone "Cockpit Recorder" UI.
//  Shows external USB-C audio route badge, live dBFS meter, large one-tap
//  Arm / Record / Stop controls, chunk counter, battery %, and saved bundles.
//

import SwiftUI

struct CockpitRecorderView: View {
    @State private var controller = CockpitRecorderController()
    @State private var isPresentingShareSheet: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    routeStatusPill
                    levelMeterCard
                    primaryControlsCard
                    telemetryGrid
                    autoStartCard
                    savedBundlesSection
                }
                .padding()
            }
            .navigationTitle("Cockpit Recorder")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isPresentingShareSheet = true
                    } label: {
                        Label("Share to iPad", systemImage: "ipad.and.arrow.forward")
                    }
                }
            }
            .sheet(isPresented: $isPresentingShareSheet) {
                ShareRecorderHostSheet(bundles: controller.savedBundles)
            }
            .task {
                await controller.onAppear()
            }
        }
    }

    // MARK: - USB Audio Route Status Pill

    @ViewBuilder
    private var routeStatusPill: some View {
        let isExternal = controller.inputRoute.isExternal
        let isUSB = controller.inputRoute.isUSB
        let badgeTitle = isUSB ? "USB Audio Detected" : (isExternal ? "External Mic Detected" : "Built-In Mic Active")
        HStack(spacing: 12) {
            Image(systemName: isExternal ? "cable.connector.horizontal" : "exclamationmark.triangle.fill")
                .font(.title3.bold())
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 2) {
                Text(badgeTitle)
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(controller.inputRoute.portName)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
            }

            Spacer()

            Text(isExternal ? "READY" : "CHECK CABLE")
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.22), in: Capsule())
                .foregroundStyle(.white)
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isExternal ? Color.green.gradient : Color.orange.gradient)
        )
    }

    // MARK: - Live Audio Level Meter

    @ViewBuilder
    private var levelMeterCard: some View {
        let normalized = max(0.0, min(1.0, Double((controller.audioLevelDBFS + 60.0) / 60.0)))
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Input Level")
                    .font(.subheadline.bold())
                Spacer()
                Text(String(format: "%.0f dBFS", controller.audioLevelDBFS))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.18))
                    RoundedRectangle(cornerRadius: 6)
                        .fill(meterColor(normalized: normalized))
                        .frame(width: max(4, geo.size.width * normalized))
                        .animation(.linear(duration: 0.12), value: normalized)
                }
            }
            .frame(height: 14)
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemGroupedBackground)))
    }

    private func meterColor(normalized: Double) -> Color {
        if normalized > 0.90 { return .red }
        if normalized > 0.65 { return .yellow }
        return .green
    }

    // MARK: - Primary Controls

    @ViewBuilder
    private var primaryControlsCard: some View {
        VStack(spacing: 16) {
            Text(formattedElapsed(controller.elapsedTime))
                .font(.system(size: 44, weight: .bold, design: .monospaced))
                .foregroundStyle(controller.mode == .recording ? .red : .primary)

            if let sessionID = controller.activeSessionID {
                Text("Session: \(sessionID)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if case .error(let msg) = controller.mode {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 14) {
                switch controller.mode {
                case .idle, .error:
                    Button {
                        Task { await controller.arm() }
                    } label: {
                        Label("Arm", systemImage: "shield.lefthalf.filled")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button {
                        Task { await controller.startRecording() }
                    } label: {
                        Label("Record", systemImage: "record.circle")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                case .armed:
                    Button {
                        controller.disarm()
                    } label: {
                        Label("Disarm", systemImage: "xmark.circle")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        Task { await controller.startRecording() }
                    } label: {
                        Label("Record Now", systemImage: "record.circle.fill")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                case .recording:
                    Button {
                        Task { await controller.stopRecording() }
                    } label: {
                        Label("Stop Recording", systemImage: "stop.circle.fill")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 72)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                case .starting:
                    ProgressView("Starting recorder...")
                        .frame(maxWidth: .infinity, minHeight: 72)

                case .stopping:
                    ProgressView("Sealing bundle...")
                        .frame(maxWidth: .infinity, minHeight: 72)
                }
            }

            if controller.mode == .recording {
                Text("Chunks seal every 60s in background audio mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))
    }

    // MARK: - Telemetry Counters

    @ViewBuilder
    private var telemetryGrid: some View {
        HStack(spacing: 12) {
            statBox(title: "Chunks", value: "\(controller.completedChunkCount)", icon: "internaldrive")
            statBox(
                title: "GPS",
                value: controller.hasGPSFix ? (controller.currentSpeedKnots.map { String(format: "%.0f kt", $0) } ?? "Fix (-- kt)") : "No Fix",
                icon: "location"
            )
            statBox(title: "Battery", value: "\(controller.batteryPercent)%", icon: "battery.75")
        }
    }

    @ViewBuilder
    private func statBox(title: String, value: String, icon: String) -> some View {
        VStack(spacing: 4) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }

    // MARK: - Auto-Start & Tail Config

    @ViewBuilder
    private var autoStartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("GPS Speed Auto-Start Backup (\(Int(controller.autoStartSpeedKnots)) kt)", isOn: $controller.gpsAutoStartEnabled)
                .font(.subheadline)
            TextField("Aircraft Tail (Optional, e.g. N12345)", text: $controller.configuredAircraftTail)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemGroupedBackground)))
    }

    // MARK: - Saved Sessions

    @ViewBuilder
    private var savedBundlesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recorded Bundles")
                    .font(.headline)
                Spacer()
                Button("Refresh") {
                    Task { await controller.refreshSavedBundlesAsync() }
                }
                .font(.caption)
            }

            if controller.savedBundles.isEmpty {
                Text("No captured flight bundles on this device yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(controller.savedBundles) { bundle in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bundle.sessionID)
                                .font(.subheadline.monospaced())
                            Text("\(bundle.chunkCount) chunks • \(ByteCountFormatter.string(fromByteCount: bundle.totalBytes, countStyle: .file)) • \(bundle.hasGPS ? "GPS" : "Audio Only")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: bundle.sealed ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .foregroundStyle(bundle.sealed ? .green : .orange)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemGroupedBackground)))
                }
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemGroupedBackground)))
    }

    private func formattedElapsed(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

#Preview {
    CockpitRecorderView()
}
