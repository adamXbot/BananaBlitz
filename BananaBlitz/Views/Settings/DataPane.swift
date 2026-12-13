import AppKit
import SwiftUI

/// Settings ▸ Data: the maintenance actions, exports, snapshots and the
/// reset. Nothing here is a preference; it is the setup the app needs to
/// keep working and the ways out when it does not.
struct DataPane: View {
    @Environment(AppState.self) private var appState
    @Environment(SchedulerService.self) private var scheduler
    @Environment(\.openWindow) private var openWindow

    @State private var recoveryStatus: String?
    @State private var historyStatus: String?
    @State private var dryRunPresentation: DryRunPresentation?
    @State private var selfTestPresentation: SelfTest.Presentation?
    @State private var isRescanning = false
    @State private var isRunningSelfTest = false
    @State private var isPreparingDryRun = false
    @State private var isCreatingSnapshot = false
    @State private var sheetTask: Task<Void, Never>?

    private var isPreparingSheet: Bool {
        isRunningSelfTest || isPreparingDryRun
    }

    var body: some View {
        Section("Targets") {
            Button(isRescanning ? "Re-scanning…" : "Re-scan All Targets") {
                guard !isRescanning, !appState.isCurrentlyCleaning else { return }
                isRescanning = true
                let preScanLastCleanDate = appState.lastCleanDate
                Task.detached(priority: .userInitiated) {
                    let summary = TargetScanner.shared.summariseAll()
                    await MainActor.run {
                        // Don't overwrite post-clean sizes if a clean started
                        // or finished while this scan was in flight.
                        if !appState.isCurrentlyCleaning, appState.lastCleanDate == preScanLastCleanDate {
                            appState.applyScanSummary(summary)
                        }
                        isRescanning = false
                    }
                }
            }
            .disabled(isRescanning || appState.isCurrentlyCleaning)
            .accessibilityIdentifier(AccessibilityID.Settings.rescan)

            Button(isRunningSelfTest ? "Running Self-Test…" : "Run Self-Test…") {
                guard !isPreparingSheet else { return }
                isRunningSelfTest = true
                sheetTask = Task {
                    let reports = await Task.detached(priority: .userInitiated) {
                        SelfTest.run()
                    }.value
                    isRunningSelfTest = false
                    guard !Task.isCancelled else { return }
                    selfTestPresentation = SelfTest.Presentation(reports: reports)
                }
            }
            .disabled(isPreparingSheet)
            .accessibilityIdentifier(AccessibilityID.Settings.selfTest)

            Button(isPreparingDryRun ? "Preparing Preview…" : "Preview Next Clean…") {
                guard !isPreparingSheet else { return }
                isPreparingDryRun = true
                // Preview what the *scheduled* run will actually do: apply
                // the same unattended downgrade so the sheet doesn't show a
                // destructive lock that won't happen on schedule.
                let jobs = SchedulerService.sanitiseForUnattendedRun(
                    appState.snapshotCleaningJobs(),
                    allowAggressive: appState.allowAggressiveScheduledClean
                )
                sheetTask = Task {
                    let reports = await Task.detached(priority: .userInitiated) {
                        DryRun.plan(jobs: jobs)
                    }.value
                    isPreparingDryRun = false
                    guard !Task.isCancelled else { return }
                    dryRunPresentation = DryRunPresentation(reports: reports)
                }
            }
            .disabled(isPreparingSheet)
            .accessibilityIdentifier(AccessibilityID.Settings.dryRun)
        }
        .onDisappear {
            sheetTask?.cancel()
            sheetTask = nil
            isRunningSelfTest = false
            isPreparingDryRun = false
        }
        // `.sheet(item:)` hands the data to the sheet: with `isPresented` plus
        // a separate array the sheet could open with an empty report list.
        .sheet(item: $dryRunPresentation) { presentation in
            DryRunSheet(reports: presentation.reports) { dryRunPresentation = nil }
        }
        .sheet(item: $selfTestPresentation) { presentation in
            SelfTestSheet(reports: presentation.reports) { selfTestPresentation = nil }
        }

        Section("Recovery") {
            Button("Save Recovery Script…") {
                if let message = ExportActions.saveRecoveryScript() {
                    recoveryStatus = message
                }
            }
            .accessibilityIdentifier(AccessibilityID.Settings.saveRecoveryScript)

            VStack(alignment: .leading, spacing: 4) {
                Button(isCreatingSnapshot ? "Creating Snapshot…" : "Create Local Snapshot") {
                    createSnapshot()
                }
                .disabled(isCreatingSnapshot)
                .accessibilityIdentifier(AccessibilityID.Settings.createSnapshot)
                if let recoveryStatus {
                    Text(recoveryStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(AccessibilityID.Settings.recoveryStatus)
                        // New identity per message: a text whose string merely
                        // changes can keep a stale accessibility value.
                        .id(recoveryStatus)
                }
            }
        }

        Section("History") {
            VStack(alignment: .leading, spacing: 4) {
                Button("Export Cleaning History…") {
                    if let message = ExportActions.exportHistory(appState.cleaningHistory) {
                        historyStatus = message
                    }
                }
                .accessibilityIdentifier(AccessibilityID.Settings.exportHistory)
                if let historyStatus {
                    Text(historyStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(AccessibilityID.Settings.historyStatus)
                        .id(historyStatus)
                }
            }
        }

        Section("Reset") {
            SurfaceDestructiveButton(
                "Reset All Settings…",
                gate: .confirm,
                question: "Reset all BananaBlitz settings?",
                consequence: "This clears your cleaning history, the reclaimed total, your target selection, strategies and schedule, then restarts setup. It cannot be undone. Directories you have locked stay locked: use Unlock in the Targets tab or the recovery script for those.",
                confirmTitle: "Reset Everything"
            ) {
                guard !appState.isCurrentlyCleaning else { return }
                scheduler.stop()
                appState.resetAll()
                // Close Settings so setup is not left behind it. The dialog is
                // key right now and Settings is its parent; the close is
                // deferred a tick because a window cannot close while the
                // dialog sheet is still attached to it.
                let keyWindow = NSApplication.shared.keyWindow
                let settings = keyWindow?.sheetParent ?? keyWindow
                DispatchQueue.main.async {
                    settings?.close()
                    NSApplication.shared.activate()
                    openWindow(id: "onboarding")
                }
            }
            .disabled(appState.isCurrentlyCleaning)
        }
    }

    // MARK: - Snapshot

    private func createSnapshot() {
        guard !isCreatingSnapshot else { return }
        isCreatingSnapshot = true
        recoveryStatus = "Creating local snapshot…"
        SnapshotService.shared.createSnapshot { result in
            isCreatingSnapshot = false
            switch result {
            case .success(let name):
                let label = name.map { " \($0)" } ?? ""
                recoveryStatus = "Local snapshot\(label) created. Restore individual files by entering Time Machine."
            case .failure(let message):
                recoveryStatus = "Snapshot failed: \(message)"
            }
        }
    }
}
