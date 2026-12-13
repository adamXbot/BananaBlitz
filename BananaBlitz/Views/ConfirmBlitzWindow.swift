import SwiftUI

/// Root of the "Confirm Blitz" window opened from the menu bar popover.
/// Wraps `DryRunSheet` so the preview, warning copy and recovery-script
/// offer are identical to the onboarding confirmation.
struct ConfirmBlitzWindow: View {
    /// `nil` only if macOS restores the window without its value.
    let presentation: DryRunPresentation?

    @Environment(AppState.self) private var appState
    @Environment(SchedulerService.self) private var scheduler
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        let validPresentation = presentation?.isFromCurrentLaunch == true ? presentation : nil
        DryRunSheet(
            reports: validPresentation?.reports ?? [],
            title: "Confirm Blitz",
            confirmTitle: "Blitz Now",
            confirmRole: .destructive,
            onClose: close,
            onConfirm: {
                guard let validPresentation else {
                    close()
                    return
                }
                // Execute the reviewed strategies intersected with currently
                // enabled targets: a target deselected while this window was
                // open is dropped, and a concurrent strategy change cannot
                // silently escalate a wipe to a destructive lock.
                let approvedJobs = validPresentation.jobs(enabledTargetIDs: appState.enabledTargetIDs)
                if !approvedJobs.isEmpty {
                    scheduler.performManualCleanRecordingOutcome(jobs: approvedJobs)
                }
                close()
            }
        )
        .onAppear {
            if validPresentation == nil {
                close()
            }
        }
    }

    private func close() {
        if let presentation {
            dismissWindow(id: "confirm-blitz", value: presentation)
        } else {
            dismissWindow(id: "confirm-blitz")
        }
    }
}
