import SwiftUI

/// Step 2: Guide the user to grant Full Disk Access.
struct PermissionStepView: View {
    @Environment(AppState.self) private var appState
    @State private var hasAccess = false
    @State private var pollAttempts = 0
    @State private var showTroubleshooting = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            // Icon
            ZStack {
                Circle()
                    .fill(hasAccess ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                    .frame(width: 80, height: 80)

                Image(systemName: hasAccess ? "checkmark.shield.fill" : "lock.shield")
                    .font(.system(size: 36))
                    .foregroundStyle(hasAccess ? .green : .orange)
                    .symbolEffect(.bounce, value: hasAccess)
            }

            VStack(spacing: 8) {
                Text(hasAccess ? "Full Disk Access Granted" : "Full Disk Access Required")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .accessibilityIdentifier(AccessibilityID.Onboarding.permissionTitle)

                Text(hasAccess
                     ? "BananaBlitz can now access and clean protected system folders."
                     : "BananaBlitz needs Full Disk Access to read and clean protected folders in ~/Library.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }

            if !hasAccess {
                VStack(spacing: 16) {
                    // Why this is needed — set expectations about the broad grant.
                    Text("BananaBlitz runs outside the macOS sandbox so it can reach the tracking folders System Settings keeps hidden. It only ever touches the targets you enable, and you can revoke this access anytime in System Settings.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        // Without this the stack squeezes the paragraph to one
                        // truncated line ("…reach the tracking fold…").
                        .fixedSize(horizontal: false, vertical: true)

                    // Steps
                    VStack(alignment: .leading, spacing: 12) {
                        stepRow(number: 1, text: "Click the button below to open System Settings")
                        stepRow(number: 2, text: "Find BananaBlitz in the Full Disk Access list")
                        stepRow(number: 3, text: "Toggle it ON and come back here")
                    }
                    .padding(.horizontal, 60)

                    // Open Settings button
                    Button {
                        PermissionChecker.shared.openFullDiskAccessSettings()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "gear")
                                .font(.system(size: 14))
                            Text("Open System Settings")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color(.controlBackgroundColor))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.Onboarding.openSystemSettings)

                    // Polling indicator
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking for access...")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }

                    // Surfaced only after a while of unsuccessful polling, so a
                    // user who toggled the wrong app or needs a relaunch isn't
                    // stuck staring at an endless spinner.
                    if showTroubleshooting {
                        VStack(spacing: 8) {
                            Text("Still waiting? Make sure you toggled **BananaBlitz** specifically, then quit and reopen — macOS sometimes needs a relaunch to apply Full Disk Access.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 400)

                            Button("Quit BananaBlitz") {
                                NSApplication.shared.terminate(nil)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.blue)
                        }
                        .transition(.opacity)
                    }
                }
            }

            Spacer()
        }
        .padding(24)
        .task { await pollFullDiskAccess() }
    }

    // MARK: - Components

    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.orange.opacity(0.8)))

            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Polling

    /// Poll off-main with timer tolerance so TCC/filesystem probes never block
    /// the UI thread and cancellation happens automatically on disappear.
    private func pollFullDiskAccess() async {
        while !Task.isCancelled {
            let access = await Task.detached(priority: .utility) {
                PermissionChecker.shared.hasFullDiskAccess()
            }.value

            await MainActor.run {
                if hasAccess != access {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        hasAccess = access
                    }
                }
                if appState.fullDiskAccessGranted != access {
                    appState.fullDiskAccessGranted = access
                }
                if !access {
                    pollAttempts += 1
                    // ~16s of polling with no access → offer troubleshooting.
                    if pollAttempts >= 8 && !showTroubleshooting {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            showTroubleshooting = true
                        }
                    }
                }
            }

            if access { return }
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
        }
    }
}
