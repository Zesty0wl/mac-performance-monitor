import AppKit
import Combine
import MacPerfMonitorCore
import SwiftUI

@MainActor
final class CombinedStatusItemController: NSObject, NSPopoverDelegate {
    var onPopoverOpened: (() -> Void)?

    private static let panelDefaultsKey = "combinedMenuBarPanel"
    /// Stable identity for the status item, so macOS remembers where the user
    /// Command-dragged it. Without one, every relaunch (an update, a login)
    /// inserts the item at the default slot beside the notch, where a crowded
    /// menu bar hides it with no indication (#120).
    static let statusItemAutosaveName = "MacPerfMonitorCombined"
    private static let alarmImage: NSImage = {
        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size, flipped: false) { rect in
            guard
                let base = NSImage(
                    systemSymbolName: "exclamationmark.triangle.fill",
                    accessibilityDescription: nil),
                let symbol = base.withSymbolConfiguration(
                    .init(pointSize: 10, weight: .semibold))
            else { return false }
            symbol.draw(in: rect)
            NSColor.systemRed.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }()

    private let model: SamplerModel
    private let appState: AppState
    private let helperManager: HelperManager
    private let updateController: UpdateController
    private let components: AppComponentsManager
    private let languageManager: AppLanguageManager
    private let configuration: CombinedMenuBarConfiguration
    private let notchDisplay: NotchDisplayController

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var cancellables = Set<AnyCancellable>()
    private var shownSignature: String?
    private var shownAlarmCount: Int?
    /// The read-outs last drawn, so the leak marker can follow the image when
    /// the item changes width.
    private var shownReadouts: [CombinedMenuBarReadout] = []
    /// The red memory growth marker, laid over the room the RAM cell keeps for
    /// it: the read-out image is a template, so it cannot carry the red itself.
    private var leakMarker: StatusItemMarkerView?
    private var buttonFrameObserver: NSObjectProtocol?
    private var activeConsumer: MenuListKind?
    private var gpuSamplingActive = false
    /// Whether the open popover is showing the GPU panel, which is registered
    /// as a live GPU surface so the device is read every tick while it shows.
    private var gpuPanelLive = false
    private var currentPanel: CombinedMenuBarPanel
    private lazy var panelSelection = CombinedMenuBarPanelSelection(panel: currentPanel)

    private lazy var menuClock = MenuClock(
        source: model.liveTick.eraseToAnyPublisher(),
        onOpen: { [model] in model.requestImmediateTick() },
        onActiveChange: { [weak self] active in self?.popoverActivityChanged(active) })

    init(
        model: SamplerModel, appState: AppState, helperManager: HelperManager,
        updateController: UpdateController, components: AppComponentsManager,
        languageManager: AppLanguageManager,
        configuration: CombinedMenuBarConfiguration, notchDisplay: NotchDisplayController
    ) {
        self.model = model
        self.appState = appState
        self.helperManager = helperManager
        self.updateController = updateController
        self.components = components
        self.languageManager = languageManager
        self.configuration = configuration
        self.notchDisplay = notchDisplay
        currentPanel = .metric(
            UserDefaults.standard.string(forKey: Self.panelDefaultsKey)
                .flatMap(MenuBarMetric.init(rawValue:)) ?? configuration.focusedMetric)
        super.init()
    }

    func start() {
        model.menuBarTick
            .sink { [weak self] _ in
                self?.refreshImage()
                self?.reconcileMenuClock()
            }
            .store(in: &cancellables)
        model.$activeAlerts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshImage() }
            .store(in: &cancellables)
        configuration.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.configurationChanged()
                }
            }
            .store(in: &cancellables)
        components.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.applyVisibility(state.menuBarItem) }
            .store(in: &cancellables)
        applyVisibility(components.menuBarItem)
        reconcileGPUSampling()
    }

    /// Install or remove the status item to match the switch. Removing it is the
    /// same deregistration the quit path uses, so macOS records a deliberate
    /// removal rather than a vanished item.
    private func applyVisibility(_ shouldShow: Bool) {
        if shouldShow {
            if statusItem == nil { AppLog.ui.notice("menu bar item shown") }
            installItem()
        } else if statusItem != nil {
            AppLog.ui.notice("menu bar item hidden by preference")
            menuClock.close()
            popover?.performClose(nil)
            popover = nil
            removeLeakMarker()
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            shownSignature = nil
        }
    }

    private func installItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = Self.statusItemAutosaveName
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.imagePosition = .imageOnly
        if let button = item.button {
            // The image moves inside the button when the item grows or shrinks,
            // so the leak marker is placed again whenever the button resizes.
            button.postsFrameChangedNotifications = true
            buttonFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.placeLeakMarker() }
            }
        }
        statusItem = item
        shownAlarmCount = nil
        refreshImage()
    }

    func tearDownForQuit() {
        menuClock.close()
        popover?.performClose(nil)
        popover = nil
        removeLeakMarker()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        model.setGPUSamplingEnabled(false)
        gpuSamplingActive = false
        if gpuPanelLive {
            gpuPanelLive = false
            model.removeGPUConsumer()
        }
    }

    private func configurationChanged() {
        if !configuration.selectedMetrics.contains(configuration.focusedMetric),
            let first = configuration.selectedMetrics.first
        {
            configuration.focusedMetric = first
        }
        shownSignature = nil
        refreshImage()
        reconcileGPUSampling()
    }

    private func refreshImage() {
        guard let button = statusItem?.button else { return }
        let metrics =
            configuration.presentation == .focus
            ? [configuration.focusedMetric] : configuration.selectedMetrics
        let readouts = CombinedMenuBarReadouts.current(
            for: metrics, model: model, memoryReadout: configuration.memoryReadout)
        let alarmCount = model.activeAlerts.count
        let signature =
            "\(configuration.presentation.rawValue)|\(alarmCount)|"
            + readouts.map {
                "\($0.metric.rawValue):\($0.value):\($0.secondaryValue ?? ""):\($0.isAlarm)"
                    + ":\($0.showsLeakMarker)"
            }.joined(separator: "|")
        guard signature != shownSignature else { return }
        button.image = CombinedMenuBarImage.image(
            readouts: readouts, presentation: configuration.presentation)
        if shownAlarmCount != alarmCount {
            button.imagePosition = alarmCount > 0 ? .imageLeading : .imageOnly
            button.attributedTitle = alarmTitle(count: alarmCount)
            shownAlarmCount = alarmCount
        }
        shownReadouts = readouts
        placeLeakMarker()
        // The marker is drawn over the image, so it is spelled out here for
        // the tooltip and VoiceOver, right after the read-out it marks.
        let summary = readouts.map { readout in
            let text = [
                configuration.title(for: readout.metric), readout.value, readout.secondaryValue,
            ]
            .compactMap { $0 }.joined(separator: " ")
            return readout.showsLeakMarker ? text + ", " + t("Possible memory leak") : text
        }.joined(separator: ", ")
        let alarmSuffix =
            alarmCount > 0 ? ", " + t("Active alerts: %@", alarmCount.formatted()) : ""
        button.toolTip = summary + alarmSuffix
        button.setAccessibilityLabel("\(AppInfo.displayName), \(summary)\(alarmSuffix)")
        shownSignature = signature
    }

    private func alarmTitle(count: Int) -> NSAttributedString {
        guard count > 0 else { return NSAttributedString(string: "") }
        let attachment = NSTextAttachment()
        attachment.image = Self.alarmImage
        attachment.bounds = NSRect(x: 0, y: -1, width: 12, height: 12)
        let title = NSMutableAttributedString(
            attributedString: NSAttributedString(attachment: attachment))
        if count > 1 {
            title.append(
                NSAttributedString(
                    string: "\(count)",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                        .foregroundColor: NSColor.systemRed,
                        .baselineOffset: 1,
                    ]))
        }
        return title
    }

    /// What a click on the status item does.
    enum ClickAction: Equatable {
        /// Show the popover, on the clicked panel when the click landed on one.
        case open
        /// The popover is open and on screen: show the clicked panel in it.
        case switchPanel(CombinedMenuBarPanel)
        /// The popover is open and on screen, and the click was on its own panel.
        case close
        /// NSPopover still reports the popover open, but its window is not where
        /// the user can see it: close it and open it again beside the item.
        case reopen
    }

    /// Decides what a click does. Whether the popover is on screen is asked
    /// separately from whether NSPopover reports it shown, because the two can
    /// disagree: NSPopover keeps reporting itself shown after its window was
    /// ordered out behind its back, or was left behind on another Space or
    /// display. Trusting `isShown` alone, the click then only switched the panel
    /// of, or closed, a popover nobody could see, so nothing appeared.
    static func clickAction(
        popoverShown: Bool, popoverOnScreen: Bool,
        clicked: CombinedMenuBarPanel?, current: CombinedMenuBarPanel
    ) -> ClickAction {
        guard popoverShown else { return .open }
        guard popoverOnScreen else { return .reopen }
        if let clicked, clicked != current { return .switchPanel(clicked) }
        return .close
    }

    /// Why the popover's window is not where the user can see it, or nil when it
    /// is: ordered in, on the active Space, and on the status item's display.
    private static func offScreenReason(
        of popover: NSPopover, beside button: NSStatusBarButton
    ) -> String? {
        guard let window = popover.contentViewController?.view.window else { return "no window" }
        if !window.isVisible { return "window ordered out" }
        if !window.isOnActiveSpace { return "window on another Space" }
        if let display = displayID(of: window.screen),
            let buttonDisplay = displayID(of: button.window?.screen), display != buttonDisplay
        {
            return "window on another display"
        }
        return nil
    }

    private static func displayID(of screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Lays the red memory growth marker over the room the marked cell keeps for
    /// it, or hides it. Runs after each redraw and whenever the button resizes,
    /// since the image moves inside the button when the item changes width.
    private func placeLeakMarker() {
        guard let button = statusItem?.button else { return }
        guard
            let rect = CombinedMenuBarImage.leakMarkerRects(
                readouts: shownReadouts, presentation: configuration.presentation
            ).first
        else {
            leakMarker?.isHidden = true
            return
        }
        let marker = leakMarker ?? makeLeakMarker(in: button)
        let imageRect =
            (button.cell as? NSButtonCell)?.imageRect(forBounds: button.bounds) ?? button.bounds
        marker.frame = NSRect(
            x: imageRect.minX + rect.minX, y: imageRect.midY - rect.height / 2,
            width: rect.width, height: rect.height)
        marker.isHidden = false
    }

    private func makeLeakMarker(in button: NSStatusBarButton) -> StatusItemMarkerView {
        let marker = StatusItemMarkerView(image: Self.alarmImage)
        button.addSubview(marker)
        leakMarker = marker
        return marker
    }

    private func removeLeakMarker() {
        if let buttonFrameObserver {
            NotificationCenter.default.removeObserver(buttonFrameObserver)
        }
        buttonFrameObserver = nil
        leakMarker?.removeFromSuperview()
        leakMarker = nil
        shownReadouts = []
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        let panel = clickedPanel(in: button)
        var offScreen: String?
        if let popover, popover.isShown {
            offScreen = Self.offScreenReason(of: popover, beside: button)
        }
        switch Self.clickAction(
            popoverShown: popover?.isShown == true, popoverOnScreen: offScreen == nil,
            clicked: panel, current: currentPanel)
        {
        case .switchPanel(let panel):
            panelSelection.panel = panel
            selectPanel(panel)
            popover?.contentViewController?.view.window?.makeKey()
            return
        case .close:
            popover?.performClose(sender)
            return
        case .reopen:
            AppLog.ui.notice(
                "status item clicked while its popover was open but off screen (\(offScreen ?? "unknown", privacy: .public)); reopening it"
            )
            popover?.close()
            // Drops the closed popover with its SwiftUI content, so the open
            // below builds a fresh one.
            reconcileMenuClock()
        case .open:
            break
        }
        if let panel {
            panelSelection.panel = panel
            selectPanel(panel)
        }
        let popover = popover ?? makePopover()
        self.popover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        reconcileMenuClock()
        if popover.isShown { onPopoverOpened?() }
        popover.contentViewController?.view.window?.makeKey()
    }

    private func makePopover() -> NSPopover {
        let popover = NSPopover()
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = false
        // Built out here, not inside the `LocaleRootView` closure: that closure is
        // stored in the popover's own root view, and creating `[weak popover]`
        // inside it makes the outer closure capture `popover` strongly. The
        // resulting cycle kept every closed popover alive with its SwiftUI graph
        // still observing the models, about 25 MB per open (#145).
        let dismiss: () -> Void = { [weak popover] in popover?.performClose(nil) }
        let content = LocaleRootView(languageManager: languageManager) {
            CombinedMenuBarContentView(
                selection: self.panelSelection,
                selectionChanged: { [weak self] panel in self?.selectPanel(panel) },
                dismiss: dismiss
            )
            .environmentObject(self.model)
            .environmentObject(self.model.menuLists)
            .environmentObject(self.appState)
            .environmentObject(self.helperManager)
            .environmentObject(self.updateController)
            .environmentObject(self.menuClock)
            .environmentObject(self.components)
            .environmentObject(self.configuration)
            .environmentObject(self.notchDisplay)
        }
        let hosting = PopoverHostingController(rootView: content)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        return popover
    }

    private func clickedPanel(in button: NSStatusBarButton) -> CombinedMenuBarPanel? {
        let metrics =
            configuration.presentation == .focus
            ? [configuration.focusedMetric] : configuration.selectedMetrics
        guard !metrics.isEmpty else { return nil }
        let readouts = CombinedMenuBarReadouts.current(
            for: metrics, model: model, memoryReadout: configuration.memoryReadout)
        let local: NSPoint
        if let event = NSApp.currentEvent,
            (event.type == .leftMouseDown || event.type == .leftMouseUp),
            event.window === button.window
        {
            local = button.convert(event.locationInWindow, from: nil)
        } else if let window = button.window {
            let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            local = button.convert(windowPoint, from: nil)
        } else {
            return configuration.presentation == .focus ? .metric(metrics[0]) : nil
        }

        let imageRect =
            (button.cell as? NSButtonCell)?.imageRect(forBounds: button.bounds)
            ?? NSRect(
                x: (button.bounds.width - (button.image?.size.width ?? 0)) / 2,
                y: 0, width: button.image?.size.width ?? button.bounds.width,
                height: button.bounds.height)
        let alertRect =
            model.activeAlerts.isEmpty
            ? nil
            : (button.cell as? NSButtonCell)?.titleRect(forBounds: button.bounds)
        return Self.panel(
            at: local, imageRect: imageRect, alertRect: alertRect,
            readouts: readouts, presentation: configuration.presentation)
    }

    static func panel(
        at point: NSPoint, imageRect: NSRect, alertRect: NSRect?,
        readouts: [CombinedMenuBarReadout], presentation: MenuBarPresentation
    ) -> CombinedMenuBarPanel? {
        if let alertRect, alertRect.contains(point) { return .alerts }
        let imageX = min(max(point.x - imageRect.minX, 0), imageRect.width)
        return CombinedMenuBarImage.metric(
            at: imageX, readouts: readouts, presentation: presentation
        ).map {
            .metric($0)
        }
    }

    private func selectPanel(_ panel: CombinedMenuBarPanel) {
        guard panel != currentPanel else {
            reconcileGPUSampling()
            return
        }
        currentPanel = panel
        if case .metric(let metric) = panel {
            UserDefaults.standard.set(metric.rawValue, forKey: Self.panelDefaultsKey)
        }
        if popover?.isShown == true {
            replaceActiveConsumer(with: consumerKind(for: panel))
            model.requestImmediateTick()
        }
        reconcileGPUSampling()
    }

    private func popoverActivityChanged(_ active: Bool) {
        model.setPopoverVisible(active)
        if active {
            replaceActiveConsumer(with: consumerKind(for: currentPanel))
        } else {
            replaceActiveConsumer(with: nil)
        }
        reconcileGPUSampling()
    }

    private func replaceActiveConsumer(with kind: MenuListKind?) {
        if let activeConsumer { model.removePopoverProcessConsumer(activeConsumer) }
        activeConsumer = kind
        if let kind { model.addPopoverProcessConsumer(kind) }
    }

    private func consumerKind(for panel: CombinedMenuBarPanel) -> MenuListKind? {
        switch panel {
        case .alerts, .metric(.pressure): return .footprint
        case .metric(.cpu): return .cpu
        case .metric(.energy): return .energy
        case .metric(.network): return .network
        case .metric(.disk): return .disk
        case .metric(.gpu): return .gpu
        case .metric(.temperature), .metric(.freeSpace): return nil
        }
    }

    private func reconcileGPUSampling() {
        // Temperature rides the GPU/SMC read path, so a visible temperature
        // readout or panel keeps that path live exactly like the GPU ones.
        let panelLive =
            popover?.isShown == true
            && (currentPanel == .metric(.gpu) || currentPanel == .metric(.temperature))
        if panelLive != gpuPanelLive {
            gpuPanelLive = panelLive
            if panelLive { model.addGPUConsumer() } else { model.removeGPUConsumer() }
        }
        let shouldSample =
            configuration.selectedMetrics.contains(.gpu)
            || configuration.selectedMetrics.contains(.temperature) || panelLive
        guard shouldSample != gpuSamplingActive else { return }
        gpuSamplingActive = shouldSample
        model.setGPUSamplingEnabled(shouldSample)
    }

    private func reconcileMenuClock() {
        guard let popover else { return }
        if popover.isShown {
            menuClock.open()
        } else {
            menuClock.close()
            // Release the closed popover with its SwiftUI content: a retained
            // hosting controller kept observing the menu lists and re-rendered
            // the hidden panel on every table tick. The next open rebuilds it.
            self.popover = nil
        }
        reconcileGPUSampling()
    }

    func popoverDidClose(_ notification: Notification) {
        reconcileMenuClock()
    }
}

/// A marker drawn over the status item's button, such as the red memory growth
/// triangle. Clicks pass through to the button, so a click on it opens the
/// panel of the cell it marks, and it stays out of the accessibility tree,
/// since the button's label says it in words.
private final class StatusItemMarkerView: NSView {
    private let image: NSImage

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("StatusItemMarkerView does not support NSCoder")
    }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
