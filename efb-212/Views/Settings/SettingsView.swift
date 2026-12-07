//
//  SettingsView.swift
//  efb-212
//
//  Real Settings tab replacing placeholder.
//  Shows app version, build number, feedback link, chart info, and legal section.
//  Per CONTEXT.md: in-app "Send Feedback" link in Settings for TestFlight users.
//

import SwiftUI

struct SettingsView: View {
    @AppStorage(AppState.preferCockpitRecorderKey) private var preferCockpitRecorderOnCompact: Bool = true

    var body: some View {
        NavigationStack {
            Form {
                // Section 0: Cockpit Recorder
                Section("Cockpit Recorder") {
                    Toggle("Open Recorder First on iPhone", isOn: $preferCockpitRecorderOnCompact)
                    Text("Opens compact screens directly on the Cockpit Recorder tab without activating the map or live transcription.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Section 0b: External Transcription (Optional)
                Section("External Transcription (Optional)") {
                    NavigationLink {
                        ExternalTranscriptionSettingsView()
                    } label: {
                        LabeledContent("OpenAI-Compatible STT") {
                            let cfg = ExternalTranscriptionSettingsStore().loadConfig()
                            Text(cfg.isEnabled ? "Enabled" : "Off")
                                .foregroundStyle(cfg.isEnabled ? .green : .secondary)
                        }
                    }
                    Text("Off by default. Configure an optional OpenAI-compatible /v1/audio/transcriptions endpoint for post-flight A/B comparisons.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Section 1: About
                Section("About") {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("Build", value: buildNumber)
                }

                // Section 2: Feedback
                Section("Feedback") {
                    Link("Send Feedback", destination: feedbackURL)
                    Text("You can also take a screenshot in TestFlight to send feedback directly to the developer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Section 3: Charts
                Section("Charts") {
                    Text("Chart downloads managed automatically. VFR sectional charts follow the FAA 56-day cycle.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Section 4: Legal
                Section("Legal") {
                    LabeledContent("License", value: "MPL-2.0")
                    Link("Source Code", destination: URL(string: "https://github.com/quartermint/openefb")!)
                }
            }
            .navigationTitle("Settings")
        }
    }

    // MARK: - Computed Properties

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    private var feedbackURL: URL {
        URL(string: "mailto:feedback@quartermint.com?subject=OpenEFB%20Beta%20Feedback")!
    }
}


struct ExternalTranscriptionSettingsView: View {
    @State private var isEnabled = false
    @State private var baseURLString = ""
    @State private var modelID = ""
    @State private var timeoutSeconds: Double = ExternalTranscriptionConfig.defaultTimeoutSeconds
    @State private var apiTokenInput = ""
    @State private var hasStoredToken = false
    @State private var isTestingConnection = false
    @State private var connectionMessage: String?
    @State private var connectionSucceeded = false
    @State private var keyErrorMessage: String?

    private let store = ExternalTranscriptionSettingsStore()

    var body: some View {
        Form {
            Section {
                Toggle("Enable External STT", isOn: $isEnabled)
                Text("When enabled, Pipeline B in flight A/B comparisons sends audio chunks to your configured endpoint.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Endpoint Configuration") {
                TextField("Base URL (e.g. https://stt.example.com)", text: $baseURLString)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Model ID (e.g. whisper-large-v3)", text: $modelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Stepper(
                    value: $timeoutSeconds,
                    in: ExternalTranscriptionConfig.validTimeoutRange,
                    step: 5
                ) {
                    LabeledContent("Chunk Timeout") {
                        Text("\(Int(timeoutSeconds))s")
                            .monospacedDigit()
                    }
                }
            }

            Section("API Token (Keychain)") {
                SecureField(
                    hasStoredToken ? "Replace saved Keychain token" : "Optional Bearer token",
                    text: $apiTokenInput
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                HStack {
                    Button("Save Token") {
                        saveToken()
                    }
                    .disabled(
                        apiTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) == nil
                    )

                    Spacer()

                    if hasStoredToken {
                        Button("Clear Token", role: .destructive) {
                            clearToken()
                        }
                    }
                }

                LabeledContent("Keychain Status") {
                    Text(hasStoredToken ? "Saved" : "None")
                        .foregroundStyle(hasStoredToken ? .green : .secondary)
                }

                if let keyErrorMessage {
                    Text(keyErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    Task { await testConnection() }
                } label: {
                    HStack {
                        Text(isTestingConnection ? "Testing Connection…" : "Test Connection")
                        Spacer()
                        if isTestingConnection {
                            ProgressView()
                        }
                    }
                }
                .disabled(
                    isTestingConnection
                        || ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) == nil
                        || modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )

                if let connectionMessage {
                    Text(connectionMessage)
                        .font(.caption)
                        .foregroundStyle(connectionSucceeded ? .green : .red)
                }
            }
        }
        .navigationTitle("External STT")
        .onAppear {
            loadState()
        }
        .onChange(of: isEnabled) { _, _ in persistConfig() }
        .onChange(of: baseURLString) { _, _ in
            persistConfig()
            refreshTokenStatus()
        }
        .onChange(of: modelID) { _, _ in persistConfig() }
        .onChange(of: timeoutSeconds) { _, _ in persistConfig() }
    }

    private func loadState() {
        let cfg = store.loadConfig()
        isEnabled = cfg.isEnabled
        baseURLString = cfg.baseURLString
        modelID = cfg.modelID
        timeoutSeconds = cfg.timeoutSeconds
        refreshTokenStatus()
    }

    private func refreshTokenStatus() {
        if let url = ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) {
            hasStoredToken = (try? store.loadToken(for: url)) != nil
        } else {
            hasStoredToken = false
        }
    }

    private func persistConfig() {
        store.saveConfig(
            ExternalTranscriptionConfig(
                isEnabled: isEnabled,
                baseURLString: baseURLString,
                modelID: modelID,
                timeoutSeconds: timeoutSeconds
            )
        )
    }

    private func saveToken() {
        keyErrorMessage = nil
        guard let url = ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) else {
            keyErrorMessage = "Enter a valid http:// or https:// base URL before saving a token."
            return
        }
        do {
            try store.saveToken(apiTokenInput, for: url)
            apiTokenInput = ""
            refreshTokenStatus()
        } catch {
            keyErrorMessage = error.localizedDescription
        }
    }

    private func clearToken() {
        keyErrorMessage = nil
        guard let url = ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) else {
            hasStoredToken = false
            return
        }
        do {
            try store.deleteToken(for: url)
            apiTokenInput = ""
            hasStoredToken = false
        } catch {
            keyErrorMessage = error.localizedDescription
        }
    }

    private func testConnection() async {
        persistConfig()
        guard let url = ExternalTranscriptionConfig.validatedBaseURL(from: baseURLString) else {
            connectionSucceeded = false
            connectionMessage = "Enter a valid http:// or https:// base URL."
            return
        }
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            connectionSucceeded = false
            connectionMessage = "Enter a model ID."
            return
        }

        isTestingConnection = true
        connectionMessage = nil
        defer { isTestingConnection = false }

        do {
            let token = try store.loadToken(for: url)
            let client = ExternalSTTClient(
                baseURL: url,
                modelID: trimmedModel,
                apiToken: token,
                timeoutSeconds: timeoutSeconds
            )
            let models = try await client.testConnection()
            connectionSucceeded = true
            if models.isEmpty {
                connectionMessage = "Connected (/v1/models returned empty list)."
            } else if models.contains(trimmedModel) {
                connectionMessage = "Connected · model '\(trimmedModel)' available (\(models.count) listed)."
            } else {
                connectionMessage = "Connected (\(models.count) models); '\(trimmedModel)' not listed."
            }
        } catch {
            connectionSucceeded = false
            connectionMessage = error.localizedDescription
        }
    }
}

#Preview {
    SettingsView()
}
