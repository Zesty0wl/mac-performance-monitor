import AppIntents
import AppKit
import Combine
import MacPerfMonitorCore
import MacPerfMonitorIPC
import MacPerfMonitorRemote
import ServiceManagement
import SwiftUI
import UserNotifications

/// Process entry point.
///
/// There must be no `main.swift` in this target: the `@main` attribute on
/// `MacPerfMonitorMain` below is the entry point. The package builds this as an
/// SPM executable, which `Scripts/bundle.sh` wraps into `MacPerfMonitor.app`.
///
/// `main()` first handles the `--uninstall` maintenance flag, used by
/// `Scripts/MacPerfMonitor-Uninstall.sh` to tear down this app's Login Item and
/// privileged-helper Background Task Management registrations *from inside the
/// real bundle* before the bundle is deleted. Doing it here — rather than
/// letting the shell `rm -rf` the bundle while its `SMAppService` registrations
/// are still live — is what stops macOS leaving orphaned BTM records that
/// relaunch a deleted app. Any normal launch hands off to the SwiftUI lifecycle.
@main
enum MacPerfMonitorMain {
    static func main() {
        if CommandLine.arguments.contains("--uninstall") {
            ServiceUninstaller.runAndExit()
        }
        // Headless chart-pipeline benchmark (see ChartBenchmark). Runs before the
        // single-instance guard so it can be used while the real app is running.
        if MainActor.assumeIsolated({ ChartBenchmark.runIfRequested() }) {
            exit(0)
        }
        // Ask's model evaluation (see AskEvaluation). Headless, no history.
        if MainActor.assumeIsolated({ AskEvaluation.runIfRequested() }) {
            exit(0)
        }
        SingleInstanceGuard.activateExistingAndExitIfRunning()
        AppLanguagePreflight.run()
        MacPerfMonitorApp.main()
    }
}

/// Keeps one copy of the app per user session.
///
/// LaunchServices coalesces repeat launches within a session, but on macOS 26/27
/// a stale Background Task Management registration can have RunningBoard
/// demand-launch a *second* copy of the same bundle directly, bypassing that.
/// This in-process check is the safety net: if another instance of this bundle
/// id is already running in this session as we start up, hand off to it and
/// exit, so a duplicate or stale registration can never leave two live menu bar
/// apps that each respawn when the other is killed (the field-reported "I quit
/// it and it comes straight back" symptom). Runs before the SwiftUI lifecycle so
/// the duplicate never builds its menu bar items or starts sampling.
///
/// Other users' sessions are deliberately out of scope: `NSRunningApplication`
/// lists only this session's apps, so everyone on a shared Mac can run their own
/// copy. The app no longer sets `LSMultipleInstancesProhibited`, which allowed
/// one copy across all sessions and told the second user it was already running.
private enum SingleInstanceGuard {
    static func activateExistingAndExitIfRunning() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let myPID = NSRunningApplication.current.processIdentifier
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != myPID && !$0.isTerminated }
        guard let existing else { return }
        NSLog(
            "MacPerfMonitor: another instance (pid \(existing.processIdentifier)) is already running: activating it and exiting"
        )
        existing.activate()
        // Activating alone only raises whatever is already on screen, and this
        // app usually has nothing on screen. Tell the surviving instance to open
        // its window, so launching the app again is always a way back in, even
        // when it has no menu bar item and no Dock icon. Delivered immediately
        // because this process is about to exit.
        DistributedNotificationCenter.default().postNotificationName(
            .macperfmonitorShowMainWindowFromLaunch, object: nil, userInfo: nil,
            deliverImmediately: true)
        exit(0)
    }
}

/// Best-effort teardown of the app's `SMAppService` registrations, invoked via
/// the `--uninstall` flag. Unregistering the Login Item (`SMAppService.mainApp`)
/// and the helper LaunchDaemon (`SMAppService.daemon`) removes their Background
/// Task Management records so the deleted app is not relaunched and no orphaned
/// "Open at Login" / daemon entries linger. Failures are logged, never fatal —
/// the shell uninstaller must keep going and finish removing everything else.
private enum ServiceUninstaller {
    static func runAndExit() -> Never {
        unregister(SMAppService.mainApp, label: "login item")
        unregister(
            SMAppService.daemon(plistName: HelperConstants.daemonPlistName),
            label: "helper daemon")
        exit(0)
    }

    private static func unregister(_ service: SMAppService, label: String) {
        do {
            try service.unregister()
            print("MacPerfMonitor --uninstall: unregistered \(label)")
        } catch {
            // Not-registered / not-found is the common, harmless case.
            print(
                "MacPerfMonitor --uninstall: \(label) unregister skipped: "
                    + error.localizedDescription)
        }
    }
}

/// The MacPerfMonitor SwiftUI app.
///
/// The window is the app's primary surface; the menu bar item and the history
/// logger are optional components alongside it (see
/// `docs/app-presence-design.md`). The bundle declares `LSUIElement` so the
/// process starts quiet, and `PresenceController` promotes it to a regular
/// application whenever a window is open. Sampling runs from launch in the app
/// delegate, independent of any window, so the menu bar item stays live and
/// within budget while no window is up.
struct MacPerfMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The combined menu bar item is an AppKit `NSStatusItem` managed by the app
        // delegate, not a SwiftUI `MenuBarExtra`. A `MenuBarExtra` cannot be removed at quit on
        // macOS 26/27 (retracting it spins SwiftUI into an infinite loop), which is
        // what let the system demand-relaunch the app after the user quit it; an
        // AppKit item removes cleanly. So this scene tree is only the app's windows.
        windows
    }

    /// The app's windows and settings scene.
    @SceneBuilder private var windows: some Scene {
        // The main window is the app's primary scene now that the MenuBarExtra is
        // gone, so SwiftUI would auto-present it at launch. This is a menu-bar app,
        // which must start to the menu bar rather than pop a (blank, not-yet-key)
        // window, so suppress the launch presentation. It still opens on demand via
        // `openWindow(id:)` from the menubar panels.
        Window(AppInfo.displayName, id: WindowID.main) {
            LocaleRootView(languageManager: appDelegate.languageManager) {
                MainWindowGate()
                    .windowFullScreenBehavior(.enabled)
                    .environmentObject(appDelegate.model)
                    .environment(\.samplerModel, appDelegate.model)
                    .environmentObject(appDelegate.model.menuLists)
                    .environmentObject(appDelegate.appState)
                    .environmentObject(appDelegate.helperManager)
                    .environmentObject(appDelegate.fullDiskAccessManager)
                    .environmentObject(appDelegate.loginItemManager)
                    .environmentObject(appDelegate.monitorSelection)
                    .environmentObject(appDelegate.remote)
                    .environmentObject(appDelegate.groupStore)
                    .environmentObject(appDelegate.components)
            }
        }
        .defaultSize(width: MainWindowSize.defaultWidth, height: MainWindowSize.defaultHeight)
        .windowToolbarStyle(.unifiedCompact)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            CommandMenu("Ask") {
                Button("Ask About This Mac") {
                    WindowOpenBridge.shared.open(id: WindowID.ask)
                }
                .disabled(!AskAvailability.systemSupports)
            }
            CommandMenu("Processes") {
                Button("Find Open File or Port\u{2026}") {
                    WindowOpenBridge.shared.open(id: WindowID.find)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            CommandMenu("Network") {
                Button("Network Scan") {
                    AppLog.ui.notice("Network Scan command invoked")
                    appDelegate.appState.mainWindowOpen = true
                    appDelegate.appState.mainWindowVisible = true
                    appDelegate.appState.showNetworkScanner = true
                    appDelegate.appState.requestedMainTab = .network
                    NotificationCenter.default.post(
                        name: .macperfmonitorShowMainWindow, object: nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            }
            CommandMenu("Disk") {
                Button("Disk Map") {
                    AppLog.ui.notice("Disk Map command invoked")
                    appDelegate.appState.mainWindowOpen = true
                    appDelegate.appState.mainWindowVisible = true
                    appDelegate.appState.showDiskMap = true
                    appDelegate.appState.requestedMainTab = .diskUsage
                    NotificationCenter.default.post(
                        name: .macperfmonitorShowMainWindow, object: nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }

        Window("Ask About This Mac", id: WindowID.ask) {
            LocaleRootView(languageManager: appDelegate.languageManager) {
                AskView(model: appDelegate.askModel)
            }
        }
        .defaultSize(width: 780, height: 760)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Settings {
            LocaleRootView(languageManager: appDelegate.languageManager) {
                SettingsView()
                    .environmentObject(appDelegate.alertSettings)
                    .environmentObject(appDelegate.model)
                    .environmentObject(appDelegate.helperManager)
                    .environmentObject(appDelegate.fullDiskAccessManager)
                    .environmentObject(appDelegate.loginItemManager)
                    .environmentObject(appDelegate.components)
                    .environmentObject(appDelegate.menuBarConfiguration)
                    .environmentObject(appDelegate.updateController)
                    .environmentObject(appDelegate.remote)
            }
        }

        Window(AppInfo.onboardingWindowTitle, id: WindowID.onboarding) {
            LocaleRootView(languageManager: appDelegate.languageManager) {
                OnboardingView()
                    .environmentObject(appDelegate.onboarding)
                    .environmentObject(appDelegate.components)
                    .environmentObject(appDelegate.loginItemManager)
                    .environmentObject(appDelegate.helperManager)
                    .environmentObject(appDelegate.fullDiskAccessManager)
                    .environmentObject(appDelegate.menuBarConfiguration)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // Until setup completes, the scene system itself presents the wizard at
        // launch. The notification path below depends on a status item view
        // being mounted before the post; this one has no such ordering to lose.
        .defaultLaunchBehavior(appDelegate.onboarding.hasCompletedSetup ? .suppressed : .presented)

        // The Memory Inspector: one resizable window per inspected process,
        // keyed on a self-contained `InspectorTarget` value. It deliberately gets
        // only the helper manager (for the privileged read path) and NOT the
        // sampler model, so it never subscribes to the per-tick sample stream —
        // it shows on-demand tool snapshots, not live data.
        WindowGroup(id: WindowID.inspector, for: InspectorTarget.self) { $target in
            if let target {
                LocaleRootView(languageManager: appDelegate.languageManager) {
                    MemoryInspectorView(target: target)
                        .environmentObject(appDelegate.helperManager)
                }
            }
        }
        .defaultSize(width: 800, height: 660)

        // Open files & sockets: one resizable window per process, keyed on a
        // self-contained `OpenFilesTarget`. Like the inspector it gets only the
        // helper manager (for the privileged read path) and never the sampler
        // model, so it doesn't subscribe to the per-tick sample stream — the
        // descriptor list is read once on demand with an explicit Refresh.
        WindowGroup(id: WindowID.openFiles, for: OpenFilesTarget.self) { $target in
            if let target {
                LocaleRootView(languageManager: appDelegate.languageManager) {
                    OpenFilesView(target: target)
                        .environmentObject(appDelegate.helperManager)
                }
            }
        }
        .defaultSize(width: 600, height: 560)

        // Find: one window that searches every process's open files and
        // sockets on request. It is handed the sampler as a plain reference,
        // to select a result's process, and never observes it.
        Window("Find Open File or Port", id: WindowID.find) {
            LocaleRootView(languageManager: appDelegate.languageManager) {
                FindView(sampler: appDelegate.model)
                    .environmentObject(appDelegate.helperManager)
                    .environmentObject(appDelegate.appState)
            }
        }
        .defaultSize(width: 680, height: 520)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        // Threads: one resizable window per process, keyed on a self-contained
        // `ThreadsTarget`. It polls its one process on its own two-second
        // clock while visible and, like the windows above, never touches the
        // sampler model.
        WindowGroup(id: WindowID.threads, for: ThreadsTarget.self) { $target in
            if let target {
                LocaleRootView(languageManager: appDelegate.languageManager) {
                    ThreadsView(target: target)
                        .environmentObject(appDelegate.helperManager)
                }
            }
        }
        .defaultSize(width: 640, height: 520)

        WindowGroup(id: WindowID.usageTimeline, for: UsageTimelineTarget.self) { $target in
            if let target {
                LocaleRootView(languageManager: appDelegate.languageManager) {
                    UsageTimelineView(
                        model: UsageTimelineModel(
                            target: target, preferences: .standard,
                            loadHistory: appDelegate.model.loadUsageTimeline)
                    )
                    .environmentObject(appDelegate.fullDiskAccessManager)
                }
            }
        }
        .defaultSize(width: 840, height: 700)

        // AI deep dive: one window per process. Profiles the target with `sample`
        // (via the helper for protected processes) and has the on-device model
        // explain what it is doing. Gets the helper manager (privileged capture);
        // never the sampler model.
        WindowGroup(id: WindowID.deepDive, for: DeepDiveTarget.self) { $target in
            if let target {
                LocaleRootView(languageManager: appDelegate.languageManager) {
                    ProcessDeepDiveView(target: target)
                        .environmentObject(appDelegate.helperManager)
                }
            }
        }
        .defaultSize(width: 500, height: 520)
    }
}

/// Product identity shown to the user. The bundle identifier, the os_log
/// subsystem, and the internal Swift module / SPM target names are intentionally
/// left as "MacPerfMonitor" (so the approved helper, the persisted data directory, and
/// logging keep working); the visible name and the bundle's executable file are
/// "Mac Performance Monitor", so the app both presents and reports its process
/// under that name rather than "MacPerfMonitor".
enum AppInfo {
    /// The product's display name, used in window titles and menu copy.
    static let displayName = "Mac Performance Monitor"
    /// The onboarding window's title. Also used as a window-lifecycle key, so it
    /// must stay in sync with the `Window(...)` title in the scene below.
    static let onboardingWindowTitle = "Welcome to \(displayName)"

    /// Marketing version (CFBundleShortVersionString), e.g. "1.0.0".
    static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    /// Build number (CFBundleVersion), e.g. "59" — bumped every release.
    static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
}

/// Stable scene identifiers used with `openWindow`.
enum WindowID {
    static let main = "main"
    static let ask = "ask"
    static let onboarding = "onboarding"
    static let inspector = "inspector"
    static let openFiles = "open-files"
    static let threads = "threads"
    static let find = "find"
    static let usageTimeline = "usage-timeline"
    static let deepDive = "deep-dive"
}

/// Tracks whether the main window is currently open. The window's heavy content
/// (charts, the full process table) is gated on this so that closing the window
/// truly unmounts that view tree — otherwise SwiftUI keeps the closed window's
/// content subscribed to the model and re-renders it on every sample, ballooning
/// the footprint while the app is supposed to be idle in the menubar.
final class AppState: ObservableObject {
    @Published var mainWindowOpen = false

    /// Whether any part of the main window is actually on screen (not occluded,
    /// not minimized). Live animations — the Battery tab's energy-flow Canvas —
    /// pause on this so a 60 fps redraw train doesn't run for no one (which also
    /// defeats App Nap). Driven from the window's occlusion-state notifications.
    @Published var mainWindowVisible = true

    /// A tab requested by a menu-bar action. Unlike the older one-off Energy and
    /// Network flags, this also lets a visible window return to Dashboard.
    @Published var requestedMainTab: MainWindowTab?

    /// A process the app should reveal in the Processes tab's detail inspector,
    /// set when the user clicks a per-process notification (a leak or ceiling
    /// alert). The main window observes this to switch to the Processes tab and
    /// select the process, then clears it. Nil when there is nothing pending.
    @Published var navigationTarget: ProcessIdentity?
    @Published var alertInvestigation: AlertInvestigation?
    /// Evidence on another Mac, from a notification. Explorer takes it once it
    /// is showing that Mac.
    @Published var remoteInvestigation: (request: AlertInvestigation, mac: Fingerprint)?
    /// Set by Ask's chart cards: open Explorer on these charts, this period
    /// and these apps. ContentView consumes and clears it.
    @Published var explorerFocus: AskChartLink?

    /// A process awaiting a force-quit confirmation. Any surface that lists a
    /// process sets this; the single confirmation hosted on the main window
    /// resolves it, so every surface shares one safe confirm-then-kill path.
    @Published var pendingForceQuit: ProcessIdentity?

    /// A quit, suspend, resume, priority or force-quit-tree request awaiting
    /// `ProcessControlHost` on the main window, for the same reason.
    @Published var pendingProcessControl: ProcessControlRequest?

    /// A binary the user asked to inspect the code signature of (from a process
    /// row's "Codesign…" menu). Captured with its path/name at click time so the
    /// sheet survives the process exiting; the sheet hosted on the main window
    /// presents it and clears it on close.
    @Published var codesignTarget: CodesignTarget?

    /// Set by the battery menubar panel to ask the main window to open on the
    /// Battery tab. `ContentView` observes it, switches tab, and clears it — the
    /// same pattern `navigationTarget` uses for the Processes tab.
    @Published var showBatteryTab = false

    /// Set by the network menubar panel to ask the main window to open on the
    /// Network tab. Same observe-then-clear pattern as `showBatteryTab`.
    @Published var showNetworkTab = false

    /// Set by the app command to open the Network tab's Network Scan workspace.
    /// `NetworkView` consumes and clears it when that tab mounts.
    @Published var showNetworkScanner = false

    /// Set by the app command to open the Disk tab's Disk Map page.
    /// `DiskUsageView` consumes and clears it when that tab mounts.
    @Published var showDiskMap = false

    /// A `.mpmtrace` file opened from Finder, awaiting display. `ContentView`
    /// switches to the Analytics tab and `AnalyticsView` decodes and shows it,
    /// then clears this. Nil when nothing is pending.
    @Published var pendingTraceURL: URL?

    /// True when the one-time prompt offering elevated (helper-backed) coverage
    /// should be shown. Set on first launch; cleared once the user decides.
    @Published var helperPromptPending = false

    /// True when the one-time prompt offering to open the app at login should be
    /// shown. Armed on first launch, but sequenced *after* the helper prompt so
    /// the two never present at once; cleared once the user decides.
    @Published var loginItemPromptPending = false
}

extension Notification.Name {
    /// Posted when the user reopens the app (Finder/Spotlight/`open`), asking the
    /// menubar-first app to bring up its main window.
    static let macperfmonitorShowMainWindow = Notification.Name(
        "uk.co.bzwrd.macperfmonitor.showMainWindow")

    /// Posted between processes by a second copy that found this one already
    /// running, before it exits. The running instance opens its main window, so
    /// launching the app again surfaces it even with no menu bar item and no
    /// Dock icon. Distributed, because the two are separate processes, and
    /// named for this build so it never opens another build's window.
    static let macperfmonitorShowMainWindowFromLaunch = Notification.Name(
        "\(AppIdentity.bundleIdentifier).showMainWindowFromLaunch")

    /// Posted to surface the first-run education flow (on first launch, or from
    /// the menu's "How MacPerfMonitor works…" action).
    static let macperfmonitorShowOnboarding = Notification.Name(
        "uk.co.bzwrd.macperfmonitor.showOnboarding")

    /// Posted to open the Settings window. The CPU menu bar item is an AppKit
    /// `NSPopover`, so it cannot use SwiftUI's `openSettings` action directly;
    /// it posts this and the always-present `MenuBarWindowRouter` (hosted in the
    /// primary status item, which has the action) opens Settings. More reliable than
    /// `NSApp.sendAction("showSettingsWindow:")`, which fails from the popover
    /// when there is no key window.
    static let macperfmonitorShowSettings = Notification.Name(
        "uk.co.bzwrd.macperfmonitor.showSettings")
}

/// Owns the single `SamplerModel` and starts sampling at launch, so the menubar
/// is live even before any window is opened.
///
/// Main-actor isolated: NSApplicationDelegate callbacks already run on the main
/// thread, and several owned stores (e.g. `ProcessGroupStore`) are `@MainActor`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate,
    @preconcurrency UNUserNotificationCenterDelegate
{
    let model = SamplerModel()
    lazy var askModel = AskViewModel(
        sampler: model,
        openChart: { [weak self] link in self?.openAskChart(link) })
    let components = AppComponentsManager()
    /// Sharing this Mac with paired viewers, and viewing other Macs.
    lazy var remote = RemoteMonitoring(model: model)
    let languageManager = AppLanguageManager()
    let alertSettings = AlertSettings()
    let alertCenter = AlertCenter()
    let accessoryBatteries = AccessoryBatteryModel.shared
    let appState = AppState()
    let onboarding = OnboardingState()
    let helperManager = HelperManager()
    let loginItemManager = LoginItemManager()
    private let gitHubStarPrompt = GitHubStarPrompt()
    let fullDiskAccessManager = FullDiskAccessManager()
    let updateController = UpdateController()
    let monitorSelection = MonitorSelection()
    let groupStore = ProcessGroupStore.shared
    let menuBarConfiguration = CombinedMenuBarConfiguration()
    /// Owns the menu's "Hide Notch" toggle: whether the built-in display runs in
    /// its notch-free mode, so status items get the whole menu bar width.
    let notchDisplayController = NotchDisplayController()
    /// Carries SwiftUI's window-opening actions in a window of its own, so that
    /// opening a window never depends on the menu bar item existing.
    private let windowRouterHost = WindowRouterHost()
    /// The app's single AppKit-managed menu bar item and combined metric panel.
    private var combinedStatusItem: CombinedStatusItemController?
    /// Owns the activation policy: regular while a window is open, accessory
    /// otherwise, pinned regular if the user asked for a permanent Dock icon.
    fileprivate let presenceController = PresenceController()
    /// Draws the chosen metric's trend on the Dock icon.
    fileprivate var dockTileController: DockTileController?
    private var cancellables = Set<AnyCancellable>()

    /// An Ask chart card: open the main window's Explorer on those charts.
    func openAskChart(_ link: AskChartLink) {
        appState.explorerFocus = link
        appState.requestedMainTab = .analytics
        WindowOpenBridge.shared.open(id: WindowID.main)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.ui.notice("app launched (menubar)")
        gitHubStarPrompt.recordLaunch()
        LegacyAskCleanup.runIfNeeded()
        TitlebarDragProbe.install()
        AskAvailability.registerDefaults()
        AskShortcuts.updateAppShortcutParameters()

        // Per-app network tracking now uses a cheap one-shot nettop, so it's on by
        // default; a registered default makes the launch read below (and @AppStorage
        // toggles) see ON unless the user has explicitly turned it off.
        UserDefaults.standard.register(defaults: [SamplerModel.perAppNetworkDefaultsKey: true])

        // Mount the window router before anything can ask for a window, so the
        // bridge drains at once rather than queueing. It lives in its own
        // off-screen window rather than in the status item's button, so the menu
        // bar item can be turned off without stranding every window-opening path.
        windowRouterHost.start()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showMainWindowFromLaunch(_:)),
            name: .macperfmonitorShowMainWindowFromLaunch, object: nil)

        // Install one combined AppKit status item. It owns the shared popover,
        // compact read-out strip, sampling gates, and window-opening router.
        let combinedStatusItem = CombinedStatusItemController(
            model: model, appState: appState, helperManager: helperManager,
            updateController: updateController,
            components: components, languageManager: languageManager,
            configuration: menuBarConfiguration,
            notchDisplay: notchDisplayController)
        combinedStatusItem.onPopoverOpened = { [gitHubStarPrompt] in
            gitHubStarPrompt.recordUse(.menuBar)
        }
        combinedStatusItem.start()
        self.combinedStatusItem = combinedStatusItem

        // Re-assert the remembered notch choice. Runs before anything reads the
        // menu bar's width, and covers the reboot case where macOS has restored
        // the notched mode behind us.
        notchDisplayController.start()

        // Per-app network attribution is opt-in (it runs a `nettop`): apply the
        // saved setting now and keep the sampler in sync with the Settings toggle,
        // the same live-from-UserDefaults pattern the menubar items use.
        model.setPerAppNetworkTracking(
            UserDefaults.standard.bool(forKey: SamplerModel.perAppNetworkDefaultsKey))
        // Apply the saved process-table interval (default 10 s) and keep it in sync
        // with the Settings control live.
        model.setTableInterval(UserDefaults.standard.double(forKey: SamplerModel.tableIntervalKey))
        // The high-resolution logging interval — the raw-tier write frequency,
        // independent of the UI refresh interval. Retention windows/bucket are
        // pulled live inside the maintenance pass, so only the cadence needs wiring.
        model.setHighResInterval(
            UserDefaults.standard.double(forKey: SamplerModel.highResIntervalKey))
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.setPerAppNetworkTracking(
                    UserDefaults.standard.bool(forKey: SamplerModel.perAppNetworkDefaultsKey))
                model?.setTableInterval(
                    UserDefaults.standard.double(forKey: SamplerModel.tableIntervalKey))
                model?.setHighResInterval(
                    UserDefaults.standard.double(forKey: SamplerModel.highResIntervalKey))
            }
            .store(in: &cancellables)

        // Follow the windows: regular application while one is open, background
        // agent when the last one closes, unless the user pinned the Dock icon.
        startDockTile()
        presenceController.start()
        WindowOpenBridge.shared.onWindowRequested = { [presenceController] in
            presenceController.scheduleApply()
        }
        WindowOpenBridge.shared.onWillOpenWindow = { [presenceController] in
            presenceController.prepareForWindow()
        }

        // Wire alerting: ask permission once, route fired alerts to notifications,
        // and keep the sampler's alert config in sync with the user's settings.
        alertCenter.setDelegate(self)
        alertCenter.requestAuthorization()
        model.onAlertsFired = { [alertCenter] alerts in alertCenter.deliver(alerts) }
        alertCenter.onDeliveryOutcome = { [weak model] ids, outcome, attemptedAt in
            model?.recordAlertDelivery(ids, outcome: outcome, attemptedAt: attemptedAt)
        }
        accessoryBatteries.onLowBatteryAlert = { [alertCenter] alert, completion in
            alertCenter.deliverAccessoryBattery(alert, completion: completion)
        }
        model.setAlertConfig(alertSettings.config)
        alertSettings.$config
            .sink { [weak model, accessoryBatteries] config in
                model?.setAlertConfig(config)
                accessoryBatteries.configureAlerts(config)
            }
            .store(in: &cancellables)

        // Track the main window's lifecycle so its heavy content is mounted only
        // while it is actually open (keeps the menubar-only idle footprint low).
        let nc = NotificationCenter.default
        nc.addObserver(
            self, selector: #selector(mainWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification, object: nil)
        nc.addObserver(
            self, selector: #selector(mainWindowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil)
        // Track on-screen visibility (occlusion covers minimize, full cover by
        // other windows, and Space switches) so live animations can pause when
        // the window isn't visible.
        nc.addObserver(
            self, selector: #selector(mainWindowOcclusionChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: nil)

        // Start sampling at launch so the menu bar is live immediately, even
        // before any window is opened.
        model.start()

        // Drive database logging from the app's function mode: full mode logs to
        // the on-disk history store; menu-bar-only mode releases it and stops all
        // writes. The explicit apply matches the store the model already opened at
        // launch (a no-op), and later changes — from Settings, the menu-bar
        // toggle, or the startup wizard — open or close it live.
        model.setPersistenceEnabled(components.historyLogging)
        model.setMenuBarItemVisible(components.menuBarItem)
        components.$state
            .sink { [weak model] state in
                model?.setPersistenceEnabled(state.historyLogging)
                model?.setMenuBarItemVisible(state.menuBarItem)
            }
            .store(in: &cancellables)
        // Switching everything off while no window is open is a way of asking
        // the app to stop, so honour it rather than sitting there invisible.
        components.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.terminateIfNothingLeftToDo() }
            }
            .store(in: &cancellables)

        // Remote monitoring. Does nothing on the network unless it was turned on.
        remote.onNotice = { [alertCenter] notice in alertCenter.deliver(notice) }
        remote.start()

        // Wire the privileged helper: read its current status, install the
        // reader if the user already enabled it, and arm the one-time prompt
        // otherwise. Approval happens out of process, so the status is also
        // re-read whenever the app reactivates (see applicationDidBecomeActive).
        helperManager.attach(to: model)
        appState.helperPromptPending = helperManager.shouldOfferFirstRunPrompt

        // Before Sparkle installs an update it replaces the app bundle but knows
        // nothing about our root LaunchDaemon. Stop the helper first so the new
        // binary replaces a stopped one and is demand-launched fresh (parity with
        // the pkg installer's preinstall).
        updateController.onWillInstallUpdate = { [weak self] in
            self?.helperManager.stopForUpdate()
        }

        // Offer "open at login" on first run too. If the helper prompt is going
        // to show first, ContentView arms this once that one is dismissed (the
        // two are sequenced so they never present together); otherwise arm it now.
        loginItemManager.refresh()
        if !appState.helperPromptPending {
            appState.loginItemPromptPending = loginItemManager.shouldOfferFirstRunPrompt
        }

        // First run (or first run after updating to a build with the setup
        // wizard): surface the wizard. New users get the education screens plus
        // the config steps; users who already saw the education get the config
        // steps only. The onboarding scene's `defaultLaunchBehavior` presents it
        // on a cold first launch; this bridge request covers the update case and
        // queues until a router view is mounted, so it cannot be dropped by
        // launch ordering the way the old fire-once notification could.
        if !onboarding.hasCompletedSetup {
            onboarding.autoConfigOnly = onboarding.hasCompleted
            WindowOpenBridge.shared.open(id: WindowID.onboarding)
        } else if UpdateController.consumeQuietRelaunch() {
            // Relaunched by an update that installed itself while no window was
            // open. Come back the way we were: in the background.
            AppLog.ui.notice("relaunched after a quiet update: not opening the main window")
        } else if loginItemManager.shouldPresentMainWindow(menuBarEnabled: components.menuBarItem) {
            presentMainWindowAtLaunch()
        }

        // Update checks are Sparkle's own (see UpdateController): its scheduler
        // runs an overdue check at launch and fires on wake if one fell due
        // during sleep, and it follows the user's setting. Extra launch and wake
        // checks here used to bypass that setting (#177).
    }

    /// A second copy of the app was launched and handed off to us. Surface the
    /// main window, which is what the person who launched it was asking for.
    @objc private func showMainWindowFromLaunch(_ note: Notification) {
        MainActor.assumeIsolated {
            WindowOpenBridge.shared.open(id: WindowID.main)
        }
    }

    /// Ask for the main window shortly after launch, and keep asking until one
    /// exists or the attempts run out.
    ///
    /// The scene tree is not built while the delegate is still finishing launch,
    /// and a request made too early is dropped on the floor rather than queued,
    /// so a single attempt is not reliable. Each retry is cheap, they stop the
    /// moment a window exists, and the last one logs rather than failing
    /// silently, which is what a launch that shows nothing would otherwise do.
    private func presentMainWindowAtLaunch(attempt: Int = 0) {
        if NSApp.windows.contains(where: { $0.isRealAppWindow }) { return }
        guard attempt < 6 else {
            AppLog.ui.error("no window on screen after launch; giving up asking")
            return
        }
        WindowOpenBridge.shared.open(id: WindowID.main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            MainActor.assumeIsolated { self?.presentMainWindowAtLaunch(attempt: attempt + 1) }
        }
    }

    /// Whether the app has any reason to keep running once its last window has
    /// closed: a menu bar item to show, or history to record.
    private var hasBackgroundReasonToRun: Bool {
        components.state.keepsRunningWithoutWindows || remote.keepsRunning
    }

    /// Quit when the last window closes and there is nothing left to do. An app
    /// with no window, no menu bar item and no logging is running invisibly and
    /// achieving nothing, which is worse than closing.
    private func terminateIfNothingLeftToDo() {
        guard !NSApp.windows.contains(where: { $0.isRealAppWindow }) else { return }
        guard !hasBackgroundReasonToRun else { return }
        AppLog.ui.notice("last window closed with nothing left to do: quitting")
        NSApp.terminate(nil)
    }

    /// Never let AppKit make this decision. Closing the last window usually
    /// leaves the app running on purpose, to keep the menu bar item live and the
    /// logger recording; the one case where it should quit is handled by
    /// `terminateIfNothingLeftToDo`, which knows about both.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Guards the one-shot quit teardown so the deferred `.terminateNow` reply
    /// (which re-enters this method) doesn't loop.
    private var didTearDownForQuit = false

    /// Remove the menu bar item before the process exits, so macOS 26/27's
    /// `MenuBarAgent` records a deliberate removal and does not demand-relaunch the
    /// app to restore a persisted status item.
    ///
    /// On those releases MenuBarAgent persists menu-bar status items; when a quit
    /// app just lets its item vanish it logs "No server elements for status item"
    /// and bootstraps the owner again ("launch job demand") — the app comes
    /// straight back and can't be quit (confirmed on 27.0 26A5353q; macOS 25 and
    /// earlier just drop the item). The combined item is an AppKit `NSStatusItem`,
    /// so `removeStatusItem` is a clean synchronous deregistration. We defer the
    /// actual termination one brief beat so the removals flush to MenuBarAgent
    /// first; this is safe because — unlike the old `MenuBarExtra` — there is no
    /// SwiftUI scene to reconcile, so nothing loops on the terminate run loop.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if didTearDownForQuit { return .terminateNow }
        didTearDownForQuit = true
        combinedStatusItem?.tearDownForQuit()
        AppLog.ui.notice("quit: menu bar item removed; terminating")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    /// Stop the per-app network reader's `nettop` on a clean quit. An orphaned
    /// nettop would self-terminate on its next write once our pipe closes, but
    /// stopping it here is tidier and immediate.
    func applicationWillTerminate(_ notification: Notification) {
        model.setPerAppNetworkTracking(false)
        remote.stop()
    }

    /// One-shot guard so the main window registers exactly one per-process consumer
    /// while open (`didBecomeKey` can fire repeatedly), released on close — and,
    /// with hysteresis, while occluded (minimized, fully covered, other Space):
    /// an occluded window's content is unmounted (`MainWindowGate`), so keeping
    /// the heavy scan and its main-thread rebuilds running for it bought nothing.
    private var mainWindowProcessConsumerActive = false
    /// Pending occlusion release, so a Space flip or brief cover doesn't cycle
    /// the scan on and off.
    private var occlusionReleaseTimer: Timer?

    @objc private func mainWindowDidBecomeKey(_ note: Notification) {
        guard let window = note.object as? NSWindow, window.title == AppInfo.displayName else {
            return
        }
        // A key window is, by definition, on screen. Force `mainWindowVisible`
        // true here as a safety net so that even if a host's occlusion
        // notifications are unreliable, the content mounts rather than leaving a
        // blank window (MainWindowGate gates content on visibility).
        MainActor.assumeIsolated {
            appState.mainWindowOpen = true
            appState.mainWindowVisible = true
        }
        // The window's tabs (Processes, Memory, etc.) consume the per-process scan,
        // so keep it running while the window is up — including in menu-bar-only
        // mode, where it is otherwise skipped. Released in `mainWindowWillClose`
        // (and, after a grace period, on occlusion).
        occlusionReleaseTimer?.invalidate()
        occlusionReleaseTimer = nil
        model.setWindowOpen(true)
        if !mainWindowProcessConsumerActive {
            mainWindowProcessConsumerActive = true
            model.addProcessConsumer()
            // The UI-side publishes idle while nothing consumes them, so refresh
            // immediately rather than showing data as stale as the idle stretch.
            model.requestImmediateTick()
        }
        considerGitHubStarPrompt()
    }

    private func considerGitHubStarPrompt() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.onboarding.hasCompletedSetup,
                NSApp.isActive, let window = NSApp.keyWindow,
                window.title == AppInfo.displayName
            else { return }
            self.gitHubStarPrompt.recordUse(.mainWindow)
            self.gitHubStarPrompt.presentIfEligible(
                in: window, isAppActive: NSApp.isActive,
                otherPromptPending: self.appState.helperPromptPending
                    || self.appState.loginItemPromptPending
                    || self.appState.pendingForceQuit != nil
                    || self.appState.codesignTarget != nil)
        }
    }

    @objc private func mainWindowOcclusionChanged(_ note: Notification) {
        guard let window = note.object as? NSWindow, window.title == AppInfo.displayName else {
            return
        }
        let visible = window.occlusionState.contains(.visible)
        MainActor.assumeIsolated {
            if appState.mainWindowVisible != visible { appState.mainWindowVisible = visible }
            if visible {
                occlusionReleaseTimer?.invalidate()
                occlusionReleaseTimer = nil
                if appState.mainWindowOpen, !mainWindowProcessConsumerActive {
                    mainWindowProcessConsumerActive = true
                    model.addProcessConsumer()
                    // The scan may have idled while occluded; refresh at once so
                    // the re-shown tabs don't sit a full table interval stale.
                    model.requestImmediateTick()
                }
            } else if mainWindowProcessConsumerActive, occlusionReleaseTimer == nil {
                occlusionReleaseTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) {
                    [weak self] _ in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        self.occlusionReleaseTimer = nil
                        guard !self.appState.mainWindowVisible,
                            self.mainWindowProcessConsumerActive
                        else { return }
                        self.mainWindowProcessConsumerActive = false
                        self.model.removeProcessConsumer()
                    }
                }
            }
        }
    }

    @objc private func mainWindowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        let title = window.title
        if title == AppInfo.displayName {
            MainActor.assumeIsolated {
                appState.mainWindowOpen = false
                model.setWindowOpen(false)
                occlusionReleaseTimer?.invalidate()
                occlusionReleaseTimer = nil
                if mainWindowProcessConsumerActive {
                    mainWindowProcessConsumerActive = false
                    model.removeProcessConsumer()
                }
            }
        } else if title == AppInfo.onboardingWindowTitle {
            // The one-time onboarding window holds no live model subscription,
            // but reclaim its transient allocations so a mid-session replay from
            // Help doesn't leave a footprint bump behind.
            MainActor.assumeIsolated { model.requestIdleReclaim() }
        }
        // Any window closing might have been the last one. Decide on the next
        // turn of the run loop, once this window has left `NSApp.windows`.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.terminateIfNothingLeftToDo() }
        }
    }

    /// "Reopening" (relaunching from Finder/Spotlight/`open`, or clicking the
    /// optional Dock icon when no window is open) should surface the main window
    /// rather than do nothing — the menubar-first app usually has no window up.
    /// The window is opened by the always-present menubar label, which holds the
    /// SwiftUI `openWindow` action.
    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        // `flag` counts every visible window, including the router host, so ask
        // our own question instead: is there a window the user can actually see?
        // Through the bridge, not a notification: a reopen that arrives before a
        // router view has mounted queues instead of vanishing, so `open`-ing the
        // running app always ends in a window.
        if !NSApp.windows.contains(where: { $0.isRealAppWindow }) {
            WindowOpenBridge.shared.open(id: WindowID.main)
        }
        return true
    }

    /// Handle a `.mpmtrace` file opened from Finder (or the `open` command).
    /// Route it to the Analytics tab, opening the main window if the menubar-
    /// first app has none up. `AnalyticsView` decodes and displays it.
    ///
    /// Also `macperfmonitor://explorer?...` chart links, from `mpm link` or an
    /// AI agent. Those are untrusted: `AgentChartURL.parse` accepts only chart
    /// names, a bounded time range and process identities, and the only effect
    /// is opening Explorer on them.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == AgentChartURL.scheme {
            if var link = AgentChartURL.parse(url) {
                AppLog.ui.notice("opening a chart link")
                Task { @MainActor in
                    link.processes = await model.askResolve(link.processes)
                    openAskChart(link)
                }
            } else {
                AppLog.ui.notice("ignored a link the app does not handle")
            }
        }
        guard
            let url = urls.first(where: {
                $0.pathExtension.lowercased() == ProcessTraceCodec.fileExtension
            })
        else { return }
        appState.pendingTraceURL = url
        NotificationCenter.default.post(name: .macperfmonitorShowMainWindow, object: nil)
    }

    /// Re-read the helper status whenever the app becomes active. Approval is
    /// granted out of process in System Settings, so this is how an enable that
    /// was pending approval becomes live coverage without a relaunch.
    func applicationDidBecomeActive(_ notification: Notification) {
        // All three read state owned by other processes, which can take
        // hundreds of milliseconds. Activation is often a press on the title
        // bar that should start a window drag, and a blocked main thread
        // swallows it, so the reads happen off the main thread.
        helperManager.refreshInBackground()
        loginItemManager.refreshInBackground()
        // Full Disk Access is also granted out of process; re-probe so the
        // Disk Map's card and Settings reflect a fresh grant.
        fullDiskAccessManager.refreshInBackground()
        considerGitHubStarPrompt()
    }

    /// Where a remote monitoring notification leads.
    private func open(_ destination: RemoteNotice.Destination) {
        switch destination {
        case .settings:
            NotificationCenter.default.post(name: .macperfmonitorShowSettings, object: nil)
        case .explorer(let id, let investigation):
            if let id, let mac = remote.macs.first(where: { $0.id == id }) {
                appState.remoteInvestigation = investigation.map { ($0, mac.id) }
                remote.select(mac.id)
            }
            appState.requestedMainTab = .analytics
            WindowOpenBridge.shared.open(id: WindowID.main)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Present alert banners even while MacPerfMonitor is frontmost. As a menubar app
    /// it is often the active app, and without this the system would suppress
    /// the banner, so an alert could fire with nothing shown.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(
            notification.request.content.sound == nil ? [.banner] : [.banner, .sound])
    }

    /// Handle a notification click. Always surface the main window; when the
    /// alert was about a specific process (a leak or per-process ceiling), reveal
    /// that process in the Processes tab's detail inspector rather than merely
    /// bringing the app forward.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let destination = RemoteUserInfo.destination(from: userInfo) {
            open(destination)
            completionHandler()
            return
        }
        if AlertUserInfo.opensEnergy(from: userInfo) {
            appState.alertInvestigation = nil
            appState.navigationTarget = nil
            appState.requestedMainTab = .battery
        } else if let investigation = AlertUserInfo.investigation(from: userInfo),
            investigation.opensDisk
        {
            // Low disk space has no process or timeline to inspect; the Disk
            // tab shows what is using the space.
            appState.alertInvestigation = nil
            appState.navigationTarget = nil
            appState.requestedMainTab = .diskUsage
        } else if let investigation = AlertUserInfo.investigation(from: userInfo) {
            appState.alertInvestigation = investigation
            appState.requestedMainTab = .analytics
        } else if let identity = AlertUserInfo.identity(from: userInfo) {
            // Set before opening the window so a freshly mounted Processes tab
            // consumes it on appear.
            appState.navigationTarget = identity
            AppLog.ui.notice(
                "notification click: revealing pid \(identity.pid, privacy: .public)")
        }
        NotificationCenter.default.post(name: .macperfmonitorShowMainWindow, object: nil)
        completionHandler()
    }
}

/// The main window's content gate. When the window is open it shows the full
/// `ContentView`; when closed it collapses to a plain background that holds no
/// reference to the model, so the charts and process table are unmounted and
/// stop re-rendering. This is what keeps MacPerfMonitor inside its memory budget after
/// the window has been opened and closed again.
struct MainWindowGate: View {
    @EnvironmentObject private var appState: AppState
    /// Outlives the `ContentView` unmounted below while the window is hidden,
    /// so the window comes back on the tab it was showing (#189).
    @StateObject private var session = MainWindowSession()
    @State private var showsTabTitles = true
    @AppStorage(AskAvailability.enabledKey) private var askEnabled = true

    var body: some View {
        ZStack {
            if appState.mainWindowOpen && appState.mainWindowVisible {
                // Mount the heavy content only while the window is genuinely on
                // screen. When it is minimized, covered, or on another Space,
                // unmount it entirely so the whole view tree stops re-laying-out
                // on every sample (the dominant background CPU cost) and any
                // animations (the energy-flow Canvas) stop — the menu bar is a
                // separate scene and stays live regardless.
                ContentView(session: session)
            } else {
                Color(nsColor: .windowBackgroundColor)
                    .frame(
                        minWidth: MainWindowSize.minimumWidth,
                        minHeight: MainWindowSize.minimumHeight)
            }
        }
        // The tabs sit where the title would; hiding it leaves them the room.
        .toolbar(removing: .title)
        .onGeometryChange(for: Bool.self) {
            MainWindowSize.showsTabTitles(windowWidth: $0.size.width)
        } action: {
            showsTabTitles = $0
        }
        .toolbar {
            ToolbarItem(id: "main.tabs", placement: .principal) {
                MainWindowTabPicker(selection: $session.tab, showsTitles: showsTabTitles)
                    // A new control per mode, so the toolbar measures it afresh.
                    .id(showsTabTitles)
            }
            if AskAvailability.isOffered(enabled: askEnabled) {
                ToolbarItem(id: "main.ask", placement: .automatic) {
                    Button {
                        WindowOpenBridge.shared.open(id: WindowID.ask)
                    } label: {
                        Image(systemName: "sparkles")
                    }
                    .help("Ask About This Mac")
                    .accessibilityLabel("Ask About This Mac")
                }
            }
            ToolbarItem(id: "main.refresh-interval", placement: .automatic) {
                RefreshIntervalControl()
            }
        }
    }
}

/// An invisible, always-mounted SwiftUI view that carries the app's
/// window-opening plumbing.
///
/// The menu bar item is an AppKit `NSStatusItem` with no SwiftUI label, so the
/// `openWindow`/`openSettings` actions that used to live on the `MenuBarExtra`
/// label need another always-present home. That home is `WindowRouterHost`.
/// Bridges AppKit-side window-open requests (the app delegate) to SwiftUI's
/// `openWindow` action, which only exists inside a mounted view. A request that
/// arrives before any `MenuBarWindowRouter` has registered is queued and flushed
/// on registration, so launch ordering can no longer drop it the way a
/// fire-once notification with no listener could.
@MainActor
final class WindowOpenBridge {
    static let shared = WindowOpenBridge()

    private var openAction: ((String) -> Void)?
    private var pending: [String] = []

    /// Called whenever a window is asked for, including a request that is only
    /// queued. `PresenceController` uses it to re-evaluate the activation
    /// policy: a window can be created without ever becoming key, so the window
    /// notifications alone are not enough to notice that one now exists.
    var onWindowRequested: (() -> Void)?

    /// Called just before a window is opened, so `PresenceController` can make
    /// the app regular first rather than under a window that is appearing.
    var onWillOpenWindow: (() -> Void)?

    /// Called from `MenuBarWindowRouter.onAppear`; replays anything queued while
    /// no router was mounted. Last registration wins, which is fine: every
    /// router drives the same scene ids.
    func register(_ action: @escaping (String) -> Void) {
        openAction = action
        let queued = pending
        pending = []
        queued.forEach(perform)
    }

    /// Open a window scene by id now if a router is mounted, else queue it.
    func open(id: String) {
        if openAction != nil {
            perform(id)
        } else {
            AppLog.ui.notice("open window \(id, privacy: .public): queued until a router mounts")
            pending.append(id)
        }
        onWindowRequested?()
    }

    /// Note that a window was opened by some path other than `open(id:)`, such
    /// as Settings, so the policy is re-evaluated for it too.
    func noteWindowRequested() {
        onWindowRequested?()
    }

    /// For a window opened by some path other than `open(id:)`: get the
    /// activation policy ready for it first.
    func prepareForWindow() {
        onWillOpenWindow?()
    }

    private func perform(_ id: String) {
        onWillOpenWindow?()
        openAction?(id)
        confirmInFront(id)
    }

    /// Check that a window that was asked for really came up in front, and
    /// bring it forward if not. Activation can be refused or lost, and the
    /// window then opens behind whatever app is in front, which looks exactly
    /// like a click that did nothing (#178). Checked twice, because a window
    /// can take a moment to appear; each check logs what it saw, so a report
    /// of a window that will not open says why.
    private func confirmInFront(_ id: String, attempt: Int = 0) {
        let delays: [TimeInterval] = [0.4, 1.2]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let window = NSApp.windows.first {
                    $0.isRealAppWindow && $0.identifier?.rawValue.hasPrefix(id) == true
                }
                let isLast = attempt == delays.count - 1
                guard let window else {
                    if isLast {
                        AppLog.ui.error(
                            "open window \(id, privacy: .public): nothing on screen (\(PresenceController.diagnostics(), privacy: .public))"
                        )
                    } else {
                        self.confirmInFront(id, attempt: attempt + 1)
                    }
                    return
                }
                if NSApp.isActive, NSApp.keyWindow != nil, !window.isMiniaturized { return }
                AppLog.ui.notice(
                    "open window \(id, privacy: .public): not in front (\(PresenceController.diagnostics(), privacy: .public)); bringing it forward"
                )
                if window.isMiniaturized { window.deminiaturize(nil) }
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                if !isLast { self.confirmInFront(id, attempt: attempt + 1) }
            }
        }
    }
}

/// `WindowRouterHost` mounts one of these in a window of its own, so the
/// notifications posted by the popovers, the process actions, notification
/// clicks, and reopen keep opening the right window whether or not there is a
/// menu bar item.
struct MenuBarWindowRouter: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                WindowOpenBridge.shared.register { id in
                    openWindow(id: id)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macperfmonitorShowMainWindow)) {
                _ in
                WindowOpenBridge.shared.open(id: WindowID.main)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macperfmonitorShowOnboarding)) {
                _ in
                WindowOpenBridge.shared.open(id: WindowID.onboarding)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macperfmonitorShowSettings)) {
                _ in
                WindowOpenBridge.shared.prepareForWindow()
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
                WindowOpenBridge.shared.noteWindowRequested()
            }
    }
}

/// Rasterises the primary "Pressure" menubar read-out to an `NSImage` for the
/// AppKit-managed status item. Mirrors
/// `CPUMenuBarImage`/`BatteryMenuBarImage` — a "Pressure" caption over the current
/// pressure percentage, tinted green/orange/red by level — with the same
/// once-per-change caching so an unchanged tick re-renders nothing. Non-template
/// so the tint survives (the menu bar flattens template images to one colour).
@MainActor
enum MemoryMenuBarImage {
    private static var lastRender:
        (percent: Int?, level: PressureLevel, isDark: Bool, image: NSImage)?

    static func image(percent: Int?, level: PressureLevel, isDark: Bool) -> NSImage {
        if let last = lastRender, last.percent == percent, last.level == level,
            last.isDark == isDark
        {
            return last.image
        }
        let image = MenuBarReadoutImage.captionedValue(
            caption: "Pressure", captionColor: MenuBarReadoutImage.captionColor(isDark: isDark),
            value: percent.map { "\($0)%" } ?? "\u{2013}\u{2013}",
            valueColor: NSColor(level.color), widthSample: "100%")
        lastRender = (percent, level, isDark, image)
        return image
    }
}

/// Rasterises the CPU menubar read-out to an `NSImage` for the AppKit-managed
/// status item. Mirrors `MemoryMenuBarImage`'s
/// rendering and the same once-per-change caching, kept separate so the two items
/// never invalidate each other.
@MainActor
enum CPUMenuBarImage {
    private static var lastRender: (percent: Int?, level: CPULevel, isDark: Bool, image: NSImage)?

    static func image(percent: Int?, level: CPULevel, isDark: Bool) -> NSImage {
        if let last = lastRender, last.percent == percent, last.level == level,
            last.isDark == isDark
        {
            return last.image
        }
        let image = MenuBarReadoutImage.captionedValue(
            caption: "CPU", captionColor: MenuBarReadoutImage.captionColor(isDark: isDark),
            value: percent.map { "\($0)%" } ?? "\u{2013}\u{2013}",
            valueColor: NSColor(level.color), widthSample: "100%")
        lastRender = (percent, level, isDark, image)
        return image
    }
}

/// Rasterises the GPU menubar read-out — a "GPU" caption over the utilization
/// percentage, tinted green/orange/red by load — mirroring `CPUMenuBarImage` with
/// the same once-per-change caching.
@MainActor
enum GPUMenuBarImage {
    private static var lastRender: (percent: Int?, level: CPULevel, isDark: Bool, image: NSImage)?

    static func image(percent: Int?, level: CPULevel, isDark: Bool) -> NSImage {
        if let last = lastRender, last.percent == percent, last.level == level,
            last.isDark == isDark
        {
            return last.image
        }
        let image = MenuBarReadoutImage.captionedValue(
            caption: "GPU", captionColor: MenuBarReadoutImage.captionColor(isDark: isDark),
            value: percent.map { "\($0)%" } ?? "\u{2013}\u{2013}",
            valueColor: NSColor(level.color), widthSample: "100%")
        lastRender = (percent, level, isDark, image)
        return image
    }
}

/// Rasterises the battery menubar read-out, mirroring `CPUMenuBarImage` so all
/// three items read as one app: a "Battery" caption over the charge percentage,
/// tinted green/orange/red by charge level. Same once-per-change caching.
@MainActor
enum BatteryMenuBarImage {
    private static var lastRender:
        (percent: Int?, level: BatteryLevel, isDark: Bool, image: NSImage)?

    static func image(percent: Int?, level: BatteryLevel, isDark: Bool) -> NSImage {
        if let last = lastRender, last.percent == percent, last.level == level,
            last.isDark == isDark
        {
            return last.image
        }
        let image = MenuBarReadoutImage.captionedValue(
            caption: t("Battery"), captionColor: MenuBarReadoutImage.captionColor(isDark: isDark),
            value: percent.map { "\($0)%" } ?? "\u{2013}\u{2013}",
            valueColor: NSColor(level.color), widthSample: "100%")
        lastRender = (percent, level, isDark, image)
        return image
    }
}

/// Rasterises a "Energy / N W" read-out for the menu bar on a Mac with no
/// battery (a desktop), so the item shows the measured whole-machine power draw
/// instead of a charge percentage. Whole watts (no decimal) keeps it from
/// jittering every tick; the width is reserved for the widest realistic value so
/// the item doesn't twitch as the figure changes.
@MainActor
enum EnergyWattsMenuBarImage {
    private static var lastRender: (watts: Int, isDark: Bool, image: NSImage)?

    static func image(watts: Double, isDark: Bool) -> NSImage {
        let rounded = Int(watts.rounded())
        if let last = lastRender, last.watts == rounded, last.isDark == isDark {
            return last.image
        }
        let image = MenuBarReadoutImage.captionedValue(
            caption: t("Energy"), captionColor: MenuBarReadoutImage.captionColor(isDark: isDark),
            value: "\(rounded) W", valueColor: NSColor(BatteryStyle.consumer), widthSample: "199 W")
        lastRender = (rounded, isDark, image)
        return image
    }
}

/// Rasterises the network menubar read-out: two stacked lines, a download rate
/// (↓) over an upload rate (↑), so the bar shows current throughput AND its
/// direction at a glance. Mirrors `CPUMenuBarImage`'s once-per-change caching;
/// the arrows are tinted by direction and the figures use the adaptive caption
/// colour so they stay legible on a light or dark bar (non-template image).
@MainActor
enum NetworkMenuBarImage {
    private static var lastRender: (down: String, up: String, isDark: Bool, image: NSImage)?

    static func image(downText: String, upText: String, isDark: Bool) -> NSImage {
        if let last = lastRender, last.down == downText, last.up == upText, last.isDark == isDark {
            return last.image
        }
        let image = MenuBarReadoutImage.networkRows(
            down: downText, up: upText,
            color: MenuBarReadoutImage.figureColor(isDark: isDark), widthSample: "999M")
        lastRender = (downText, upText, isDark, image)
        return image
    }
}

extension NSAppearance {
    /// Whether this appearance resolves to a dark menu bar. Read from a status
    /// item's button it tracks the real bar — dark in Dark Mode and under a dark
    /// desktop picture, light otherwise — which is what the rasterised read-outs
    /// key their caption colour on (they are non-template images, so the system
    /// won't invert them for us).
    var isDarkMenuBar: Bool {
        bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

// MARK: - Dock icon trend

extension AppDelegate {
    /// Start drawing the chosen metric on the Dock icon. Runs before the
    /// presence controller starts, so the first policy change reaches it.
    fileprivate func startDockTile() {
        let dockTileController = DockTileController(model: model)
        presenceController.onPolicyChange = { [weak dockTileController] in
            dockTileController?.presenceChanged()
        }
        dockTileController.start()
        self.dockTileController = dockTileController
    }

    /// The Dock's context menu: choose what the Dock icon shows.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let dockTileController else { return nil }
        let menu = NSMenu()
        menu.addItem(dockTileController.dockMenuItem())
        return menu
    }
}
