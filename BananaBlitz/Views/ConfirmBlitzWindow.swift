import SwiftUI

/// Root of the "Confirm Blitz" window opened from the menu bar popover.
/// Wraps `DryRunSheet` so the preview, warning copy and recovery-script
/// offer are identical to the onboarding confirmation.
struct ConfirmBlitzWindow: View {
    /// `nil` only if macOS restores the window without its value.
    let presentation: DryRunPresentation?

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
                // Execute the exact (target, strategy) plan the user reviewed
                // rather than re-snapshotting AppState, so a concurrent edit
                // cannot silently escalate a wipe to a destructive lock.
                scheduler.performManualCleanRecordingOutcome(jobs: validPresentation.jobs)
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
