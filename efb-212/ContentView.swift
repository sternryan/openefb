//
//  ContentView.swift
//  efb-212
//
//  Root view -- 5-tab TabView shell.
//  Aircraft tab shows real profile management views.
//  Currency warning badge on Aircraft tab icon when any currency is warning/expired.
//

import SwiftUI
import SwiftData

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(AppState.preferCockpitRecorderKey) private var preferCockpitRecorderOnCompact: Bool = true
    @State private var didSelectInitialTab: Bool = false

    /// Number of non-current currency statuses for tab badge display.
    @State private var currencyBadgeCount: Int = 0

    /// Number of unconfirmed logbook entries for tab badge display.
    @State private var unconfirmedLogbookCount: Int = 0
    @State private var importAlertMessage: String?

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            BetaBanner()

            TabView(selection: $appState.selectedTab) {
                ForEach(AppState.orderedTabs(isCompactWidth: horizontalSizeClass == .compact), id: \.self) { tab in
                    Tab(tab.title, systemImage: tab.systemImage, value: tab) {
                        tabContent(for: tab)
                    }
                    .badge(tabBadgeCount(for: tab))
                }
            }
            .task {
                _ = await appState.runStartupRecoveryIfNeeded(modelContainer: modelContext.container)
            }
            .onAppear {
                if !didSelectInitialTab {
                    didSelectInitialTab = true
                    appState.selectedTab = AppState.resolveInitialTab(
                        isCompactWidth: horizontalSizeClass == .compact,
                        preferRecorderOnCompact: preferCockpitRecorderOnCompact
                    )
                }
                updateCurrencyBadge()
                updateLogbookBadge()
            }
            .onChange(of: appState.activePilotProfileID) { _, _ in
                updateCurrencyBadge()
            }
            .onChange(of: appState.selectedTab) { _, _ in
                updateLogbookBadge()
                updateCurrencyBadge()
            }
            .onOpenURL { url in
                guard url.pathExtension.lowercased() == "openefb" else { return }
                Task {
                    await importIncomingOpenEFBPackage(url)
                }
            }
            .alert("Flight Bundle Import", isPresented: Binding(
                get: { importAlertMessage != nil },
                set: { if !$0 { importAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { importAlertMessage = nil }
            } message: {
                Text(importAlertMessage ?? "")
            }
        }
    }

    private func importIncomingOpenEFBPackage(_ url: URL) async {
        do {
            let result = try await FlightBundleImporter.importIncomingPackage(
                from: url,
                modelContext: modelContext,
                appState: appState
            )
            appState.selectedTab = .flights
            importAlertMessage = "Imported flight \(result.sessionID) (\(result.trackPointCount) track points)."
        } catch {
            importAlertMessage = "Failed to import flight bundle: \(error.localizedDescription)"
        }
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .map:
            MapContainerView()
        case .recorder:
            CockpitRecorderView()
        case .flights:
            FlightsTabView()
        case .logbook:
            LogbookListView()
        case .aircraft:
            AircraftListView()
        case .settings:
            SettingsView()
        }
    }

    private func tabBadgeCount(for tab: AppTab) -> Int {
        switch tab {
        case .logbook: return unconfirmedLogbookCount
        case .aircraft: return currencyBadgeCount
        default: return 0
        }
    }

    // MARK: - Currency Badge Computation

    /// Fetch active pilot profile and compute how many currency statuses are non-current.
    /// Badge count shows on Aircraft tab icon (hidden when 0).
    private func updateCurrencyBadge() {
        let descriptor = FetchDescriptor<SchemaV1.PilotProfile>(
            predicate: #Predicate<SchemaV1.PilotProfile> { $0.isActive == true }
        )

        guard let activeProfiles = try? modelContext.fetch(descriptor),
              let profile = activeProfiles.first else {
            currencyBadgeCount = 0
            return
        }

        let medical = CurrencyService.medicalStatus(expiryDate: profile.medicalExpiry)
        let flightReview = CurrencyService.flightReviewStatus(reviewDate: profile.flightReviewDate)
        let nightLandings = profile.nightLandingEntries.map { (date: $0.date, count: $0.count) }
        let night = CurrencyService.nightCurrencyStatus(nightLandings: nightLandings)

        var count = 0
        if medical != .current { count += 1 }
        if flightReview != .current { count += 1 }
        if night != .current { count += 1 }

        currencyBadgeCount = count
    }

    // MARK: - Logbook Badge Computation

    /// Count unconfirmed logbook entries for tab badge display.
    private func updateLogbookBadge() {
        let descriptor = FetchDescriptor<SchemaV1.LogbookEntry>(
            predicate: #Predicate<SchemaV1.LogbookEntry> { $0.isConfirmed == false }
        )
        unconfirmedLogbookCount = (try? modelContext.fetchCount(descriptor)) ?? 0
    }
}

// MARK: - Flights Tab View

/// Flights tab with segmented control for Plans and History.
/// Defaults to History (pilots come here most often to review flights).
struct FlightsTabView: View {

    enum FlightsSection: String, CaseIterable {
        case history = "History"
        case plans = "Plans"
    }

    @State private var selectedSection: FlightsSection = .history

    var body: some View {
        VStack(spacing: 0) {
            // Segmented control at top
            Picker("", selection: $selectedSection) {
                ForEach(FlightsSection.allCases, id: \.self) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 200)
            .padding(.vertical, 8)

            // Content
            switch selectedSection {
            case .plans:
                FlightPlanView()
            case .history:
                NavigationStack {
                    FlightHistoryListView()
                }
            }
        }
    }
}

#Preview {
    ContentView()
        .environment(AppState())
        .modelContainer(for: [
            SchemaV1.AircraftProfile.self,
            SchemaV1.PilotProfile.self,
            SchemaV1.UserSettings.self,
            SchemaV1.FlightPlanRecord.self,
            SchemaV1.LogbookEntry.self
        ])
}
