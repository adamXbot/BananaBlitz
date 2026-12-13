import SwiftUI

/// A single row displaying a privacy target with its status, size, and controls.
struct TargetRowView: View {
    let target: PrivacyTarget
    let size: Int64
    let isEnabled: Bool
    let isLocked: Bool
    /// False when the path does not exist on this Mac at all (as opposed to
    /// existing but being empty), so the row can say so instead of showing
    /// nothing.
    var isPresent: Bool = true
    var isCleaning: Bool = false
    let strategy: CleaningStrategy
    let onToggle: () -> Void
    let onStrategyChange: (CleaningStrategy) -> Void
    var onVerify: (() -> Void)? = nil
    /// Explicit unlock action, offered only while `isLocked`. Cleaning never
    /// removes a lock on its own.
    var onUnlock: (() -> Void)? = nil

    @State private var isExpanded = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Main row
            HStack(spacing: 10) {
                // Status indicator
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.15))
                        .frame(width: 28, height: 28)
                    Image(systemName: statusIcon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(statusColor)
                }

                // Info
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(target.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .accessibilityIdentifier(AccessibilityID.Targets.row(target.id))

                        if isLocked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(target.description)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(isExpanded ? nil : 1)
                }

                Spacer()

                // Size, or an honest "not here" when the path doesn't exist.
                if !isPresent {
                    Text("not present on this Mac")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier(AccessibilityID.Targets.size(target.id))
                } else if size > 0 {
                    SizeLabel(bytes: size, style: .compact)
                        .accessibilityIdentifier(AccessibilityID.Targets.size(target.id))
                }

                // Toggle. The visible label is hidden, so give assistive
                // technology a real one instead of an anonymous switch.
                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { _ in onToggle() }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("Clean \(target.name)")
                .accessibilityIdentifier(AccessibilityID.Targets.toggle(target.id))

                // Disclosure affordance — signals the row expands to reveal
                // the side-effect, path, and strategy.
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() } }
            .accessibilityHint(isExpanded ? "Collapse details" : "Show side-effect, path, and strategy")

            // Expanded detail
            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                        Text("Side-effect: \(target.sideEffect)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text(target.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    
                    if target.supportedStrategies.count > 1 {
                        HStack(spacing: 4) {
                            Image(systemName: "wrench.and.screwdriver")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Text("Strategy:")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)

                            Picker("", selection: Binding(
                                get: { strategy },
                                set: { onStrategyChange($0) }
                            )) {
                                ForEach(target.supportedStrategies) { s in
                                    Text(s.displayName).tag(s)
                                }
                            }
                            .pickerStyle(.menu)
                            .controlSize(.mini)
                            .labelsHidden()
                            .accessibilityLabel("Strategy for \(target.name)")
                            .accessibilityIdentifier(AccessibilityID.Targets.strategy(target.id))
                        }
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "wrench.and.screwdriver")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Text("Strategy: \(strategy.displayName) (Only supported method)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 14) {
                        if let onVerify = onVerify {
                            Button {
                                onVerify()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                    Text("Verify state")
                                }
                                .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .opacity(isCleaning ? 0.45 : 1.0)
                            .disabled(isCleaning)
                            .accessibilityIdentifier(AccessibilityID.Targets.verify(target.id))
                        }

                        if isLocked, let onUnlock = onUnlock {
                            Button {
                                onUnlock()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.open")
                                    Text("Unlock")
                                }
                                .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.orange)
                            .opacity(isCleaning ? 0.45 : 1.0)
                            .disabled(isCleaning)
                            .help("Removes the lock file and recreates the empty directory so the system daemon can use it again. Cleaning never does this on its own.")
                            .accessibilityIdentifier(AccessibilityID.Targets.unlock(target.id))
                        }
                    }
                }
                .padding(.horizontal, 48)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? Color(.controlBackgroundColor).opacity(0.5) : .clear)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) { isHovered = hovering }
        }
    }

    private var statusColor: Color {
        if isLocked { return .orange }
        if !isEnabled { return .gray }
        return target.level.color
    }

    private var statusIcon: String {
        if isLocked { return "lock.fill" }
        if !isEnabled { return "circle.dashed" }
        return target.level.icon
    }
}
