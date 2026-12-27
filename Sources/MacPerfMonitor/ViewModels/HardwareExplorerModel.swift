import AppKit
import Combine
import Foundation
import MacPerfMonitorCore
import UniformTypeIdentifiers

/// State for the Hardware tab: the inventory, the selection, the search, and
/// the refresh in flight. One shared instance, so the inventory (a few
/// seconds of `system_profiler` per refresh) survives leaving and returning
/// to the tab; nothing here runs on the sampler's tick, the page changes only
/// when the person asks for a refresh.
@MainActor
final class HardwareExplorerModel: ObservableObject {
    static let shared = HardwareExplorerModel()
    static let overviewID = "overview"

    /// Completed sections in spec order. While a refresh runs, each section is
    /// replaced as its capture lands, so the page fills in progressively.
    @Published private(set) var sections: [HardwareSection] = [] {
        didSet { facts = mergedFacts() }
    }
    /// The sections' facts in one, kept so the overview need not merge them
    /// for every card it draws.
    private(set) var facts = HardwareFacts()
    static let leaveOutIdentifiersKey = "hardwareReportLeaveOutIdentifiers"
    @Published private(set) var isRefreshing = false
    @Published private(set) var completed = 0
    @Published private(set) var capturedAt: Date?
    @Published private(set) var lastCaptureSeconds: Double?
    @Published var selectedID: String? = HardwareExplorerModel.overviewID
    @Published var query = ""

    private var generation = 0
    private var sectionReads = 0
    private var latestRead: [String: Int] = [:]
    /// Watches for plug events from the first time the Hardware tab shows.
    private var portMonitor: PortChangeMonitor?
    /// Whether the Hardware tab is on screen, so a plug event re-reads the
    /// ports at once rather than on the next visit.
    private var isWatchingPorts = false
    /// A plug event arrived while the tab was hidden.
    private var portsChangedWhileHidden = false
    /// A page another tab linked to before the inventory holding it was
    /// read; selected when it arrives.
    private var pendingSelection: String?
    /// The sections a plug event can change: the ports themselves, and the
    /// two `system_profiler` buses whose device lists follow them.
    static let portSectionIDs = ["ports", "usb", "thunderbolt"]
    /// Disks fill and empty while the app runs, so they are read again when
    /// the page is shown and their last reading is older than this.
    static let storageMaxAge: TimeInterval = 60
    /// How often they are read while the page stays open.
    static let storageOpenAge: TimeInterval = 300
    /// A disk came or went; read once things settle.
    private var pendingStorageRead: Task<Void, Never>?
    private var storageReadAt: Date?
    private var volumeObservers: [NSObjectProtocol] = []

    var total: Int { HardwareInventory.specs.count }

    /// Facts layered over the captured ones, for previewing the overview with
    /// a chip this Mac is not (the snapshot harness renders an Ultra with it).
    @Published var previewFacts: HardwareFacts? {
        didSet { facts = mergedFacts() }
    }

    private func mergedFacts() -> HardwareFacts {
        var merged = HardwareFacts()
        for section in sections { merged.merge(section.facts) }
        if let previewFacts { merged.merge(previewFacts) }
        return merged
    }

    /// The inventory as it leaves the app, without identifiers when asked.
    private var exportSnapshot: HardwareSnapshot? {
        guard let capturedAt else { return nil }
        let snapshot = HardwareSnapshot(sections: sections, capturedAt: capturedAt)
        return leavesOutIdentifiers ? HardwarePrivacy.redacted(snapshot) : snapshot
    }

    private var leavesOutIdentifiers: Bool {
        UserDefaults.standard.bool(forKey: Self.leaveOutIdentifiersKey)
    }

    func copy(_ node: HardwareNode) {
        copyToPasteboard(
            HardwareReport.text(
                for: leavesOutIdentifiers ? HardwarePrivacy.redacted(node, in: sections) : node))
    }

    var hits: [HardwareSearchHit] {
        HardwareSearch.results(in: sections, query: query)
    }

    func section(_ id: String) -> HardwareSection? {
        sections.first { $0.id == id }
    }

    func node(withID id: String) -> HardwareNode? {
        for section in sections {
            if let found = section.root.node(withID: id) { return found }
        }
        return nil
    }

    /// Section root first, down to the node.
    func path(to id: String) -> [HardwareNode] {
        for section in sections {
            if let path = section.root.path(to: id) { return path }
        }
        return []
    }

    func sectionContaining(_ id: String) -> HardwareSection? {
        sections.first { $0.root.node(withID: id) != nil }
    }

    /// Re-capture an inventory already taken, for when how it reads changed
    /// (the temperature unit); nothing is captured if the tab was never opened.
    func refreshIfCaptured() {
        if capturedAt != nil, !isRefreshing { refresh() }
    }

    /// Open the page `id` names: at once when it has been read, otherwise
    /// as soon as the capture reaches it.
    func show(_ id: String) {
        if node(withID: id) != nil {
            selectedID = id
            pendingSelection = nil
        } else {
            pendingSelection = id
        }
    }

    private func applyPendingSelection() {
        guard let pending = pendingSelection, node(withID: pending) != nil else { return }
        selectedID = pending
        pendingSelection = nil
    }

    func refreshIfNeeded() {
        if capturedAt == nil, !isRefreshing { refresh() }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        completed = 0
        generation += 1
        let current = generation
        let started = Date()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let snapshot = HardwareInventory.capture { section in
                Task { @MainActor in
                    self.merge(section, generation: current)
                }
            }
            await MainActor.run {
                self.finish(snapshot, generation: current, started: started)
            }
        }
    }

    /// Re-read just these sections (the ports after a plug event), leaving the
    /// rest of the inventory as it was. Skipped before the first capture and
    /// while a full refresh runs, which picks the change up anyway.
    func refreshSections(_ ids: [String]) {
        guard capturedAt != nil, !isRefreshing else { return }
        let specs = ids.compactMap { HardwareInventory.spec(withID: $0) }
        guard !specs.isEmpty else { return }
        let current = generation
        sectionReads += 1
        let read = sectionReads
        for id in ids { latestRead[id] = read }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let runner = SystemProfilerRunner()
            let sections = specs.map { HardwareInventory.capture($0, runner: runner) }
            await MainActor.run {
                if ids.contains("storage") { self.storageReadAt = Date() }
                // A slower, older read must not undo a newer one.
                self.replace(
                    sections.filter { self.latestRead[$0.id] == read }, generation: current)
            }
        }
    }

    private func replace(_ replacements: [HardwareSection], generation: Int) {
        guard generation == self.generation, !isRefreshing else { return }
        for section in replacements {
            if let index = sections.firstIndex(where: { $0.id == section.id }) {
                sections[index] = section
            }
        }
        // A device that was unplugged takes its page with it; land on its
        // section rather than the overview.
        if let selected = selectedID, selected != Self.overviewID, node(withID: selected) == nil {
            selectedID =
                replacements.first { selected.hasPrefix($0.id + "/") }?.id ?? Self.overviewID
        }
    }

    /// Follow plug events while `on`: a cable, charger or device arriving or
    /// leaving re-reads the port sections about a second later. The monitor
    /// keeps running while the tab is hidden (kernel notifications, so
    /// nothing runs while nothing changes) and only notes the change, so a
    /// drive plugged in on another tab is there on return.
    func watchPorts(_ on: Bool) {
        isWatchingPorts = on
        guard on else { return }
        if portMonitor == nil {
            portMonitor = PortChangeMonitor { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isWatchingPorts {
                        self.refreshSections(Self.portSectionIDs)
                    } else {
                        self.portsChangedWhileHidden = true
                    }
                }
            }
            portMonitor?.start()
        }
        if volumeObservers.isEmpty {
            // A disk mounts some seconds after its cable goes in.
            volumeObservers = [
                NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                NSWorkspace.didRenameVolumeNotification,
            ].map { name in
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.volumesChanged()
                    }
                }
            }
        }
        refreshStorageIfStale()
        if portsChangedWhileHidden {
            portsChangedWhileHidden = false
            refreshSections(Self.portSectionIDs)
        }
    }

    /// One disk can mount several volumes, a moment apart: read once, after
    /// the last. During a full refresh the read waits its turn.
    private func volumesChanged() {
        storageReadAt = nil
        pendingStorageRead?.cancel()
        guard isWatchingPorts else { return }
        pendingStorageRead = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
            } while self?.isRefreshing == true
            self?.storageReadAt = nil
            self?.refreshStorageIfStale()
        }
    }

    /// Read the disks again if the last reading is old. Called when the page
    /// or its window is shown, so a disk that was cleared is not still
    /// reported full.
    func refreshStorageIfStale(after age: TimeInterval = storageMaxAge) {
        guard capturedAt != nil, !isRefreshing,
            storageReadAt.map({ Date().timeIntervalSince($0) > age }) ?? true
        else { return }
        storageReadAt = Date()
        refreshSections(["storage"])
    }

    private func merge(_ section: HardwareSection, generation: Int) {
        guard generation == self.generation else { return }
        completed += 1
        if let index = sections.firstIndex(where: { $0.id == section.id }) {
            sections[index] = section
        } else {
            sections.append(section)
            let order = HardwareInventory.specs.map(\.id)
            sections.sort {
                (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0)
            }
        }
        applyPendingSelection()
    }

    private func finish(_ snapshot: HardwareSnapshot, generation: Int, started: Date) {
        guard generation == self.generation else { return }
        sections = snapshot.sections
        capturedAt = snapshot.capturedAt
        storageReadAt = snapshot.capturedAt
        lastCaptureSeconds = Date().timeIntervalSince(started)
        completed = total
        isRefreshing = false
        applyPendingSelection()
        // A link to a page that is not there (the device went) lands on its
        // section.
        if let pending = pendingSelection {
            pendingSelection = nil
            selectedID = sections.first { pending.hasPrefix($0.id + "/") }?.id ?? selectedID
        }
        if let selectedID, selectedID != Self.overviewID, node(withID: selectedID) == nil {
            self.selectedID = Self.overviewID
        }
    }

    // MARK: - Export

    func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func reportText() -> String {
        guard let snapshot = exportSnapshot else { return "" }
        return HardwareReport.text(for: snapshot)
    }

    func reportJSON() -> Data? {
        guard let snapshot = exportSnapshot else { return nil }
        return try? HardwareReport.json(for: snapshot)
    }

    /// Save the report through a panel; `json` picks the format.
    func saveReport(json: Bool) {
        let panel = NSSavePanel()
        panel.title = json ? t("Save Hardware JSON") : t("Save Hardware Report")
        panel.message =
            leavesOutIdentifiers
            ? t("Serial numbers, network names and addresses are left out. Device names are kept.")
            : t("The report includes serial numbers, network names and addresses.")
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd"
        let model = facts.modelIdentifier?.replacingOccurrences(of: ",", with: "-") ?? "Mac"
        panel.nameFieldStringValue =
            "Hardware \(model) \(stamp.string(from: Date())).\(json ? "json" : "txt")"
        panel.allowedContentTypes = [json ? UTType.json : UTType.plainText]
        panel.canCreateDirectories = true
        if let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        {
            panel.directoryURL = desktop
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let data = json ? reportJSON() : reportText().data(using: .utf8)
        try? data?.write(to: url, options: .atomic)
    }
}
