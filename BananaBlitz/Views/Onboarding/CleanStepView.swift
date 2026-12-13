import SwiftUI

/// Step 5: Execute the initial clean with a satisfying animation.
struct CleanStepView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let scanResults: [String: Int64]

    @State private var isCleaning = false
    @State private var isComplete = false
    @State private var progress: Double = 0
    @State private var cleanedCount = 0
    @State private var totalReclaimed: Int64 = 0
    @State private var currentTarget: String = ""
    @State private var results: [CleaningResult] = []
    @State private var confirmation: DryRunPresentation?
    @State private var isPreparingPreview = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            if isComplete {
                completionView
            } else if isCleaning {
                cleaningView
            } else {
                readyView
            }

            Spacer()
        }
        .padding(24)
        .sheet(item: $confirmation) { confirmation in
            DryRunSheet(
                reports: confirmation.reports,
                title: "Confirm First Blitz",
                confirmTitle: "Blitz It",
                confirmRole: .destructive,
                onClose: { self.confirmation = nil },
                onConfirm: {
                    let confirmedJobs = confirmation.jobs
                    self.confirmation = nil
                    startCleaning(jobs: confirmedJobs)
                }
            )
        }
    }

    // MARK: - Ready State

    private var readyView: some View {
        VStack(spacing: 20) {
            // Banana icon
            Text("🍌")
                .font(.system(size: 70))

            VStack(spacing: 8) {
                Text("Ready to Blitz!")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .accessibilityIdentifier(AccessibilityID.Onboarding.readyTitle)

                let targets = appState.enabledTargets
                let totalSize = targets.reduce(Int64(0)) { $0 + (scanResults[$1.id] ?? 0) }

                Text("Will clean \(targets.count) targets · \(totalSize.formattedBytes) estimated")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.Onboarding.readySummary)
            }

            // Reflect the shared clean mutex: if a scheduled/catch-up clean is
            // running, show the button as busy and disabled rather than letting
            // a tap silently no-op (and the user think the first clean ran).
            let busy = appState.isCurrentlyCleaning
            CleanButton(
                title: busy ? "Cleaning…" : (isPreparingPreview ? "Previewing..." : "🍌 Blitz It!"),
                icon: "bolt.fill",
                isLoading: isPreparingPreview || busy
            ) {
                prepareConfirmation()
            }
            .frame(width: 200)
            .accessibilityIdentifier(AccessibilityID.Onboarding.blitz)
        }
    }

    // MARK: - Cleaning State

    private var cleaningView: some View {
        VStack(spacing: 20) {
            // Animated banana — spin is suppressed under Reduce Motion.
            Text("🍌")
                .font(.system(size: 60))
                .rotationEffect(.degrees(reduceMotion ? 0 : (isCleaning ? 360 : 0)))
                .animation(
                    reduceMotion ? nil : .linear(duration: 2).repeatForever(autoreverses: false),
                    value: isCleaning
                )
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text("Cleaning in progress...")
                    .font(.system(size: 18, weight: .bold, design: .rounded))

                Text(currentTarget)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            // Progress bar
            VStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(.separatorColor).opacity(0.3))

                        RoundedRectangle(cornerRadius: 4)
                            .fill(
                                LinearGradient(
                                    colors: [.bananaGold, .bananaGoldDark],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: geo.size.width * progress)
                            .animation(.easeInOut(duration: 0.3), value: progress)
                    }
                }
                .frame(height: 8)
                .frame(maxWidth: 300)

                Text("\(cleanedCount) / \(appState.enabledTargets.count) targets")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Completion State

    private var completionView: some View {
        VStack(spacing: 20) {
            // Success icon
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.15))
                    .frame(width: 80, height: 80)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: isComplete)
            }

            VStack(spacing: 8) {
                Text("All Clean! 🎉")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .accessibilityIdentifier(AccessibilityID.Onboarding.completionTitle)

                Text("\(totalReclaimed.formattedBytes) of tracking data removed")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.Onboarding.completionBytes)
            }

            // Results summary
            VStack(spacing: 4) {
                let successes = results.filter(\.success).count
                let failures = results.count - successes

                HStack(spacing: 16) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("\(successes) succeeded")
                            .font(.system(size: 12))
                    }

                    if failures > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.red)
                            Text("\(failures) failed")
                                .font(.system(size: 12))
                        }
                    }
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(AccessibilityID.Onboarding.completionSummary)
            }

            Text("BananaBlitz will continue cleaning on your chosen schedule.\nClick the 🍌 in your menu bar to manage.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Actions

    private func prepareConfirmation() {
        guard !isPreparingPreview else { return }
        // Don't open the confirm sheet while another clean holds the mutex —
        // startCleaning would acquire-fail and the tap would do nothing.
        guard !appState.isCurrentlyCleaning else { return }

        let jobs = appState.snapshotCleaningJobs()
        isPreparingPreview = true

        DispatchQueue.global(qos: .userInitiated).async {
            let reports = DryRun.plan(jobs: jobs)
            DispatchQueue.main.async {
                isPreparingPreview = false
                confirmation = DryRunPresentation(reports: reports)
            }
        }
    }

    private func startCleaning(jobs confirmedJobs: [CleaningJob]) {
        // Acquire the shared clean mutex so this first-run clean can't race a
        // scheduled / catch-up clean against the same ~/Library paths.
        guard appState.beginCleaningIfIdle() else {
            AppLog.app.debug("Onboarding clean skipped: another clean is already running")
            return
        }
        isCleaning = true

        // Execute the exact jobs reviewed in the confirmation sheet.
        let jobs = confirmedJobs

        DispatchQueue.global(qos: .userInitiated).async {
            var allResults: [CleaningResult] = []
            var postCleanStates: [String: TargetPostCleanState] = [:]
            allResults.reserveCapacity(jobs.count)
            postCleanStates.reserveCapacity(jobs.count)

            for (index, job) in jobs.enumerated() {
                DispatchQueue.main.async {
                    withAnimation {
                        currentTarget = job.target.name
                        progress = Double(index) / Double(jobs.count)
                        cleanedCount = index
                    }
                }

                let detailed = PrivacyCleaner.shared.cleanDetailed(target: job.target, strategy: job.strategy)
                allResults.append(detailed.result)
                if let state = detailed.postCleanState {
                    postCleanStates[job.target.id] = state
                }
            }

            DispatchQueue.main.async {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                    results = allResults
                    totalReclaimed = allResults.reduce(0) { $0 + $1.bytesReclaimed }
                    cleanedCount = jobs.count
                    progress = 1.0
                    isCleaning = false
                    isComplete = true

                    // Record results in a single batch publish + write.
                    appState.addResults(allResults)
                }
                // Release the shared clean mutex acquired in startCleaning().
                appState.endCleaning()
                // Patch cached sizes/locks/presence from the clean measurements
                // instead of re-scanning all 26 targets from scratch.
                appState.applyTargetStates(postCleanStates)
            }
        }
    }
}
