import SwiftUI
import AppKit

/// The menu bar popover: the shared header, the app's status, Blitz Now,
/// the dashboard, a per-level summary, then the shared footer.
struct MenuBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(SchedulerService.self) private var scheduler
    @Environment(\.openWindow) private var openWindow
    @State private var isPreparingCleanPreview = false

    private let app = SurfaceApp.bananaBlitz

    var body: some View {
        VStack(spacing: 0) {
            SurfacePopoverHeader(app: app, mark: BananaBlitzSurface.popoverMark)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider().opacity(0.3)

            if !appState.hasCompletedOnboarding {
                onboardingPrompt
            } else {
                // One shared 60-second clock refreshes relative timestamps
                // ("Cleaned 5 min ago", countdown, recent activity rows)
                // without spawning per-second timers across 30 history rows.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    VStack(spacing: 0) {
                        statusContent(now: context.date)

                        // Blitz Now button
                        actionSection

                        Divider().opacity(0.3)

                        // Dashboard: stats, failures and recent activity
                        DashboardView(referenceDate: context.date)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                }

                Divider().opacity(0.3)

                // Target summary by level
                targetSummarySection
            }

            Divider().opacity(0.3)

            // The app has no main window, so the footer is the gear and Quit.
            SurfacePopoverFooter(app: app)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 320)
        .background(Color(.windowBackgroundColor))
    }

    // MARK: - Status

    private func statusContent(now: Date) -> some View {
        HStack(alignment: .top) {
            StatusDot(color: statusColor(now: now))
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 3) {
                Text(appState.statusSummary(relativeTo: now))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.MenuBar.status)

                if scheduler.isActive, let timeLeft = scheduler.timeUntilNextClean {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                        Text("Next clean \(timeLeft)")
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(.tertiary)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AccessibilityID.MenuBar.nextClean)
                }
            }

            Spacer()

            // Schedule toggle
            VStack(alignment: .trailing, spacing: 3) {
                Text(appState.scheduleInterval.displayName)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.MenuBar.scheduleLabel)

                Button {
                    appState.isPaused.toggle()
                    scheduler.updateSchedule()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: appState.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 9))
                        Text(appState.isPaused ? "Resume" : "Pause")
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(appState.isPaused ? .orange : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(AccessibilityID.MenuBar.pauseResume)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Action

    private var actionSection: some View {
        let noTargetsEnabled = appState.enabledTargetIDs.isEmpty
        return VStack(spacing: 8) {
            // The primary action in the popover takes ⌘↩ (requiring Command
            // avoids triggering a clean with a stray double-Return).
            CleanButton(
                title: cleanButtonTitle,
                icon: "bolt.fill",
                isLoading: appState.isCurrentlyCleaning || isPreparingCleanPreview,
                isDisabled: noTargetsEnabled,
                shortcut: noTargetsEnabled ? nil : KeyboardShortcut(.return, modifiers: .command)
            ) {
                prepareManualClean()
            }
            .help(noTargetsEnabled ? "Enable at least one target in Settings ▸ Targets to run a clean." : "")
            .accessibilityIdentifier(AccessibilityID.MenuBar.blitzNow)

            if noTargetsEnabled && !appState.isCurrentlyCleaning {
                Text("No targets enabled — choose targets in Settings.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else if let outcome = appState.lastManualCleanOutcome, !appState.isCurrentlyCleaning {
                cleanOutcomeRow(outcome)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Target Summary

    private var targetSummarySection: some View {
        VStack(spacing: 2) {
            ForEach(CleaningLevel.allCases) { level in
                targetLevelRow(level)
            }
        }
        .padding(.vertical, 6)
    }

    private func targetLevelRow(_ level: CleaningLevel) -> some View {
        let targets = PrivacyTarget.targetsInLevel(level)
        let enabledCount = targets.filter { appState.isTargetEnabled($0) }.count
        let totalSize = targets.reduce(Int64(0)) { $0 + (appState.scanResults[$1.id] ?? 0) }

        return HStack(spacing: 8) {
            Text(level.emoji)
                .font(.system(size: 11))

            Text(level.displayName)
                .font(.system(size: 11, weight: .medium))

            Spacer()

            Text("\(enabledCount)/\(targets.count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)

            if totalSize > 0 {
                SizeLabel(bytes: totalSize, style: .compact)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AccessibilityID.MenuBar.levelRow(level.rawValue))
    }

    // MARK: - Onboarding Prompt

    private var onboardingPrompt: some View {
        VStack(spacing: 12) {
            Text("Welcome! Let's set up your privacy cleaning.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            CleanButton(title: "Get Started", icon: "arrow.right", shortcut: .defaultAction) {
                NSApplication.shared.activate()
                openWindow(id: "onboarding")
            }
            .accessibilityIdentifier(AccessibilityID.MenuBar.getStarted)
        }
        .padding(20)
    }

    // MARK: - Helpers

    private func statusColor(now: Date) -> Color {
        if appState.isCurrentlyCleaning { return .blue }
        if appState.isPaused { return .orange }
        guard let last = appState.lastCleanDate else { return .gray }

        let elapsed = now.timeIntervalSince(last)
        let interval = appState.scheduleInterval.rawValue

        if interval == 0 { return .green }
        if elapsed < interval { return .green }
        if elapsed < interval * 2 { return .orange }
        return .red
    }

    private var cleanButtonTitle: String {
        if appState.isCurrentlyCleaning { return "Cleaning…" }
        if isPreparingCleanPreview { return "Previewing…" }
        return "🍌 Blitz Now"
    }

    /// Inline result of the last manual blitz. Failures are also listed in
    /// the dashboard banner directly below.
    @ViewBuilder
    private func cleanOutcomeRow(_ outcome: ManualCleanOutcome) -> some View {
        HStack(spacing: 6) {
            Image(systemName: outcome.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(outcome.failed == 0 ? .green : .orange)

            if outcome.failed == 0 {
                Text("Cleaned \(outcome.succeeded - outcome.skipped) · \(outcome.bytes.formattedBytes) reclaimed"
                     + (outcome.skipped > 0 ? " · \(outcome.skipped) locked, skipped" : ""))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.MenuBar.outcome)
            } else {
                Text("\(outcome.succeeded) cleaned · \(outcome.failed) failed")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier(AccessibilityID.MenuBar.outcome)
            }
            Spacer()
        }
        .transition(.opacity)
    }

    private func prepareManualClean() {
        guard !appState.isCurrentlyCleaning, !isPreparingCleanPreview else { return }

        let jobs = appState.snapshotCleaningJobs()
        guard !jobs.isEmpty else { return }

        appState.lastManualCleanOutcome = nil // clear the previous run's result

        isPreparingCleanPreview = true
        Task.detached(priority: .userInitiated) {
            let reports = DryRun.plan(jobs: jobs)
            await MainActor.run {
                // The popover may have closed meanwhile (it does whenever the
                // app changes activation); the click still asked for this.
                isPreparingCleanPreview = false
                NSApplication.shared.activate()
                openWindow(id: "confirm-blitz", value: DryRunPresentation(reports: reports))
            }
        }
    }
}
