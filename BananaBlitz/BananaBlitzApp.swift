import SwiftUI
import AppKit

/// App entry point — a menu bar utility with no Dock icon while idle. The
/// Settings window, About, the main menu, Help and the popover chrome come
/// from the shared surface code in `Shared/MacSurfaces`.
@main
struct BananaBlitzApp: App {
    @State private var appState: AppState
    @State private var scheduler: SchedulerService
    @StateObject private var menuBar: SurfaceMenuBarPreference
    @StateObject private var updates: SurfaceUpdates
    @Environment(\.openWindow) private var openWindow

    /// Owns Sparkle's controller for the life of the app.
    private let updater: UpdaterService
    private let app = SurfaceApp.bananaBlitz

    /// Mirrors `AppState.enableKeyboardShortcut` via `@AppStorage` so the
    /// `MenuBarExtra` scene body is guaranteed to re-evaluate on macOS 14.0
    /// when the setting is toggled.
    @AppStorage(StorageKey.enableKeyboardShortcut, store: LaunchConfiguration.defaults)
    private var enableKeyboardShortcut: Bool = false

    /// Guards launch-time bootstrap so SwiftUI re-renders or popover opens
    /// never re-arm the schedule timer and push `nextCleanDate` out again.
    @State private var hasBootstrapped = false

    init() {
        // No-op unless launched by the UI test suite (see LaunchConfiguration).
        // Must run before `AppState()` or `SurfaceMenuBarPreference` read defaults.
        LaunchConfiguration.applyIfNeeded()
        // Older builds stored the menu bar icon under their own key; move it
        // before the preference object reads the shared one.
        MenuBarIconStyle.migrateLegacyPreference(in: LaunchConfiguration.defaults)
        // Dock icon only while a window is open; menu bar only otherwise.
        SurfaceActivation.shared.start()

        _appState = State(initialValue: AppState())
        _scheduler = State(initialValue: SchedulerService())
        _menuBar = StateObject(wrappedValue: SurfaceMenuBarPreference(
            defaultIcon: MenuBarIconStyle.default.rawValue,
            defaults: LaunchConfiguration.defaults
        ))

        let updater = UpdaterService()
        self.updater = updater
        _updates = StateObject(wrappedValue: SurfaceUpdates(
            driver: updater.updater,
            releaseNotes: BananaBlitzSurface.releaseNotes
        ))
    }

    /// The shared manual and shortcut windows open by default; only the
    /// welcome needs app code, because the setup wizard is the app's own.
    private var help: SurfaceHelp {
        SurfaceHelp(replayWelcome: {
            NSApplication.shared.activate()
            openWindow(id: "onboarding")
        })
    }

    var body: some Scene {
        // Menu bar icon + popover. Reading `enableKeyboardShortcut` (@AppStorage)
        // ensures the scene body re-evaluates on macOS 14.0 when toggled, while
        // `appState.enableKeyboardShortcut` stays the single source of truth.
        let _ = enableKeyboardShortcut
        MenuBarExtra {
            MenuBarView()
                .environment(appState)
                .environment(scheduler)
                .onAppear(perform: bootstrap)
        } label: {
            // Extracted into its own View so it can host `@Environment(\.openWindow)`
            // and run bootstrap via `.onAppear` immediately at app launch (the label
            // renders as soon as the menu bar item appears, without waiting for the
            // user to click the popover — essential for login launches).
            MenuBarLabel(appState: appState, menuBar: menuBar, onLaunch: bootstrap)
        }
        .menuBarExtraStyle(.window)
        .keyboardShortcut(appState.enableKeyboardShortcut ? KeyboardShortcut("b", modifiers: [.command, .control]) : nil)
        .commands {
            SurfaceCommands(app: app, help: help, updates: updates)
            BananaBlitzCommands(appState: appState)
        }

        Settings {
            SurfaceSettings(app: app, panes: panes)
                .environment(appState)
                .environment(scheduler)
        }

        SurfaceAboutWindow(app: app, help: help)

        SurfaceManualWindow(app: app)

        SurfaceShortcutsWindow(groups: [
            .standard(for: app),
            SurfaceShortcutGroup("Menu bar item", items: [
                SurfaceShortcut("⌘⌃B", "Open the menu bar item",
                                detail: "When enabled in Settings ▸ General (while BananaBlitz is active)"),
                SurfaceShortcut("⌘↩", "Blitz Now", detail: "While the menu bar item is open"),
            ]),
        ])

        // Setup wizard. Title bar kept so the window is easy to find in the
        // window switcher; `Welcome to BananaBlitz` in Help replays it.
        Window("Welcome to BananaBlitz", id: "onboarding") {
            OnboardingContainerView()
                .environment(appState)
                .environment(scheduler)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // "Blitz Now" confirmation. A real window, not a sheet on the popover:
        // the popover is a MenuBarExtra and closes on the first click outside
        // it, which includes a click inside an attached sheet, so a sheet's
        // buttons could never fire their actions.
        WindowGroup("Confirm Blitz", id: "confirm-blitz", for: DryRunPresentation.self) { $presentation in
            ConfirmBlitzWindow(presentation: presentation)
                .environment(appState)
                .environment(scheduler)
                .surfaceNotRestored()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }

    /// General first, Updates last; five tabs in all.
    private var panes: [SurfacePane] {
        [
            SurfacePane("General", systemImage: "gearshape") {
                GeneralPane(menuBar: menuBar)
            },
            SurfacePane("Targets", systemImage: "target") {
                TargetListView()
            },
            SurfacePane("Schedule", systemImage: "clock") {
                SchedulePane()
            },
            SurfacePane("Data", systemImage: "internaldrive") {
                DataPane()
            },
            .updates(updates),
        ]
    }

    /// Run once at launch (when the menu bar label appears): wire the scheduler
    /// (including catch-up cleans for missed fires), apply default targets if
    /// empty, and seed the scan, lock-state, and Full Disk Access caches.
    ///
    /// Skipped while onboarding is incomplete (so notification prompts and
    /// scheduled cleans wait for `OnboardingContainerView.finishOnboarding()`)
    /// and when hosted by the unit-test runner.
    private func bootstrap() {
        guard !hasBootstrapped else { return }
        guard Self.shouldBootstrap(
            hasCompletedOnboarding: appState.hasCompletedOnboarding,
            isRunningUnitTests: LaunchConfiguration.isRunningUnitTests
        ) else { return }
        hasBootstrapped = true

        Self.prepareCompletedLaunch(appState: appState, scheduler: scheduler)

        let startedCatchUpClean = appState.isCurrentlyCleaning
        let preScanLastCleanDate = appState.lastCleanDate

        // Seed scanResults + lockStates + Full Disk Access status off-main,
        // and sweep any orphaned `.bananablitz-bak-*` folders from an earlier
        // interrupted lock. Skip overwriting scanResults if a catch-up clean
        // ran concurrently so pre-clean bytes never clobber post-clean state.
        DispatchQueue.global(qos: .utility).async {
            if !startedCatchUpClean {
                FileSystemGuard.sweepAllOrphanedBackups()
            }
            let summary = startedCatchUpClean ? nil : TargetScanner.shared.summariseAll()
            let hasFDA = PermissionChecker.shared.hasFullDiskAccess()
            DispatchQueue.main.async {
                if let summary, !appState.isCurrentlyCleaning, appState.lastCleanDate == preScanLastCleanDate {
                    appState.applyScanSummary(summary)
                }
                appState.fullDiskAccessGranted = hasFDA
            }
        }
    }

    static func shouldBootstrap(hasCompletedOnboarding: Bool, isRunningUnitTests: Bool) -> Bool {
        hasCompletedOnboarding && !isRunningUnitTests
    }

    static func prepareCompletedLaunch(appState: AppState, scheduler: SchedulerService) {
        // If `state.json` existed but failed to read/decode, pause the schedule
        // and leave targets untouched so corrupted state never triggers an
        // unattended clean on fallback defaults. Persist the explicit empty
        // selection (a no-op when `persistenceDisabled` is set) so the next
        // launch after backing up a corrupt file doesn't re-apply level defaults.
        if appState.didFailToLoadPersistedState {
            appState.isPaused = true
            appState.savePersistedData()
        }

        // Only seed level defaults when no persisted `state.json` existed yet.
        // If `state.json` loaded with an empty target set, the user explicitly
        // deselected every target — honour that instead of re-enabling them.
        if !appState.didLoadPersistedState
            && !appState.didFailToLoadPersistedState
            && appState.enabledTargetIDs.isEmpty {
            appState.setDefaultTargets(for: appState.selectedLevel)
        }

        // Skip configure if onboarding already armed the scheduler.
        if !scheduler.isConfigured {
            scheduler.configure(with: appState)
        }
    }
}

// MARK: - File menu

/// The app's own export verbs, in File where the standard puts them. The
/// app menu and Help come from `SurfaceCommands`.
private struct BananaBlitzCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Save Recovery Script…") {
                _ = ExportActions.saveRecoveryScript()
            }
            Button("Export Cleaning History…") {
                _ = ExportActions.exportHistory(appState.cleaningHistory)
            }
        }
    }
}

// MARK: - MenuBarExtra label

/// The banana + status badge shown in the menu bar.
///
/// Extracted as its own View so it can use `@Environment(\.openWindow)` and
/// run an `.onAppear` block at app launch — the label is rendered as soon
/// as the menu bar item appears, which happens before any user interaction.
/// We use that hook to auto-open onboarding when the user hasn't completed
/// it, so users don't have to hunt for the menu bar icon on first launch.
private struct MenuBarLabel: View {
    let appState: AppState
    @ObservedObject var menuBar: SurfaceMenuBarPreference
    let onLaunch: () -> Void
    @Environment(\.openWindow) private var openWindow

    /// Guard against re-firing if SwiftUI rebuilds the label.
    @State private var hasAutoOpened = false

    private var style: MenuBarIconStyle {
        MenuBarIconStyle(rawValue: menuBar.icon) ?? .default
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MenuBarIconGlyph(style: style)

            if appState.showMenuBarStatus, let badge = currentBadge {
                statusBadge(badge)
                    // Pin to the top-right corner of the banana so the
                    // overall label still sizes to the banana's bounding
                    // box. The offset nudges the badge so it overlaps the
                    // banana's edge like a notification dot rather than
                    // floating in empty space.
                    .offset(x: 5, y: -3)
            }
        }
        .accessibilityLabel(accessibilityDescription)
        .onAppear {
            onLaunch()
            guard !hasAutoOpened,
                  !appState.hasCompletedOnboarding,
                  !LaunchConfiguration.isRunningUnitTests else { return }
            hasAutoOpened = true
            // Defer one runloop tick so the SwiftUI scene graph is fully
            // constructed before we ask it to open another window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApplication.shared.activate()
                openWindow(id: "onboarding")
            }
        }
    }

    // MARK: - Status badge

    /// One status indicator overlaid on the banana, prioritised most-urgent
    /// first. Returns `nil` for the steady-state idle case so the menu bar
    /// stays visually quiet when nothing needs attention.
    private var currentBadge: StatusBadge? {
        if !appState.hasCompletedOnboarding {
            return .init(symbol: "exclamationmark", color: .orange,
                         label: "Setup incomplete")
        }
        if appState.isCurrentlyCleaning {
            return .init(symbol: "bolt.fill", color: .blue,
                         label: "Cleaning")
        }
        if appState.isPaused {
            return .init(symbol: "pause.fill", color: .gray,
                         label: "Schedule paused")
        }
        if appState.scheduleInterval != .manual {
            // Active-but-idle: a small green dot, no inner glyph. Subtle
            // enough not to compete with the banana but tells you the
            // scheduler is armed.
            return .init(symbol: nil, color: .green,
                         label: "Schedule active")
        }
        return nil
    }

    @ViewBuilder
    private func statusBadge(_ badge: StatusBadge) -> some View {
        ZStack {
            Circle()
                .fill(badge.color)
                .frame(width: 10, height: 10)
                // Thin border that picks up the system menu bar's
                // background colour so the badge separates cleanly from
                // the banana's edge in both light and dark menu bars.
                .overlay(
                    Circle()
                        .strokeBorder(Color(NSColor.windowBackgroundColor), lineWidth: 1)
                )
            if let symbol = badge.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 6, weight: .black))
                    .foregroundStyle(.white)
            }
        }
    }

    /// The glyph changes with state, and its accessibility label says the
    /// state in words.
    private var accessibilityDescription: String {
        if let badge = currentBadge {
            return "BananaBlitz — \(badge.label)"
        }
        return "BananaBlitz"
    }
}

/// One overlaid notifier badge. `symbol == nil` renders an indicator dot
/// without an inner glyph (used for the steady "schedule active" state).
private struct StatusBadge {
    let symbol: String?
    let color: Color
    let label: String
}
