import AppKit
import Combine
import MacPerfMonitorCore
import SwiftUI

struct ExplorerLane: Identifiable {
    let definition: ExplorerLaneDefinition
    let feed: TrendFeed
    var id: String { definition.id }
}

/// One Mac in a comparison. `id` is stable for as long as the Mac is paired.
struct ComparedMac: Identifiable {
    let id: String
    let name: String
    let chip: String
    let source: any ExplorerSource
}

/// What one Mac did over the visible window, for the balance list.
struct ComparedShare: Identifiable, Equatable {
    let id: String
    var name: String
    var chip: String
    var average: Double?
    /// Average GPU power, shown beside GPU use: the same share of a larger
    /// GPU is more work.
    var gpuWatts: Double?

    /// How much of the visible window the average rests on, 0 to 1.
    var coverage = 1.0

    /// Macs that stand well apart from the typical one, and by how much. It
    /// needs three Macs, since with two neither is the odd one, and a unit that
    /// means the same on each: 20 W is much for one Mac and little for another.
    static func odd(_ shares: [ComparedShare], unit: ExplorerUnit) -> [String: Double] {
        let least: Double
        switch unit {
        case .percent, .index: least = 15
        case .celsius: least = TemperatureFormat.converter()(12) - TemperatureFormat.converter()(0)
        default: return [:]
        }
        // An average over a few minutes says little beside one over the day.
        let fullest = shares.map(\.coverage).max() ?? 0
        let known = shares.compactMap { share in
            share.coverage < fullest / 2 ? nil : share.average.map { (share.id, $0) }
        }
        guard known.count > 2 else { return [:] }
        func middle(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            let half = sorted.count / 2
            return sorted.count % 2 == 1 ? sorted[half] : (sorted[half - 1] + sorted[half]) / 2
        }
        let typical = middle(known.map(\.1))
        // Half the Macs are within this of the typical one. Several weak Macs
        // do not widen it, so they cannot hide each other.
        let usual = middle(known.map { abs($0.1 - typical) })
        return Dictionary(
            uniqueKeysWithValues: known.map { ($0.0, $0.1 - typical) }
                .filter { abs($0.1) >= max(least, usual * 3) })
    }
}

struct ExplorerReading {
    var value: Double?
    var minimum: Double?
    var maximum: Double?
    var observedAt: Date?
    var sourceDuration: Double
}

@MainActor
final class DataExplorerModel: ObservableObject {
    static let spanDefaultsKey = "historyRange.explorerSeconds"

    @Published private(set) var domain: ClosedRange<Date>
    @Published private(set) var followsLive = true
    @Published private(set) var loading = false
    @Published private(set) var preparing = false
    @Published private(set) var error: String?
    @Published private(set) var searchResults: [ExplorerProcess] = []
    @Published private(set) var observations: [ExplorerProcessObservation] = []
    @Published private(set) var observationTime: Date?
    @Published private(set) var machineRecord: ExplorerMachineRecord?
    @Published private(set) var inspecting = false
    /// The scan that covers the pinned moment has not been saved yet.
    @Published private(set) var awaitsScan = false
    @Published private(set) var lanes: [ExplorerLane] = []
    @Published private(set) var enabled = ExplorerMetrics.defaultIDs
    @Published private(set) var selectedProcesses: [ExplorerProcess] = []
    @Published private(set) var loadedAt: Date?
    @Published private(set) var sourceTier: HistoryWindow.Granularity = .raw
    @Published private(set) var alertEvidence: [MacPerfMonitorCore.Alert] = []
    /// The Macs being compared. Empty when Explorer shows one Mac.
    @Published private(set) var compared: [ComparedMac] = []
    /// Which series of a chart with several is compared, by lane.
    @Published private(set) var comparedSeries: [String: Int] = [:]
    @Published private(set) var shares: [String: [ComparedShare]] = [:]
    /// Macs whose last request failed, with the reason.
    @Published private(set) var comparisonProblems: [String: String] = [:]
    @Published var sourceQuery = ""
    @Published var processQuery = ""
    @Published var selectedLaneID = "cpu"
    @Published var focusedLaneID: String?
    @Published var showsInspector = true
    /// Lanes drawn to their tallest spike rather than fitted to the rest.
    @Published private(set) var fullScaleLaneIDs: Set<String> = []
    let cursor = ExplorerCursor()

    private(set) var system: [SystemHistoryPoint] = []
    private(set) var histories: [ExplorerProcessHistory] = []
    private var feeds: [String: TrendFeed] = [:]
    private weak var source: (any ExplorerSource)?
    private var identities: [ProcessIdentity] = []
    private var generation = 0
    private var searchGeneration = 0
    private var observationGeneration = 0
    private var active = false
    private var lastTick = Date.distantPast
    private var lastRefresh = Date.distantPast
    private var searchTask: DispatchWorkItem?
    private var scrollZoomTask: DispatchWorkItem?
    private var colors: [ProcessIdentity: Int] = [:]
    private let preparationQueue = DispatchQueue(
        label: "uk.co.bzwrd.macperfmonitor.explorer.charts", qos: .userInitiated)
    private var preparation: DispatchWorkItem?
    private var preparationGeneration = 0
    private var needsChartReplacement = false
    private var publishedFullScale: Set<String> = []
    private var tailInFlight = false
    private var liveAppended = 0
    /// When saved rows last arrived for each Mac, whatever was in them.
    private var tailAnswered: [String: Date] = [:]
    private var tailFailed = false
    /// The newest reading that came from memory, not from saved rows.
    private var lastLive: [String: Date] = [:]
    private var needsRecolour = false
    /// The Mac whose line stands out while the others fade.
    private(set) var highlightedMac: String?
    private var sharesComputed = Date.distantPast
    /// Counts redraws, so a view of the readings knows when they are new.
    private(set) var revision = 0
    /// When each Mac's saved rows were last asked for; "" is the single Mac.
    private var tailAsked: [String: Date] = [:]
    /// The refresh rate chosen in the toolbar.
    var refreshInterval: () -> TimeInterval = SamplerModel.configuredTableInterval
    private var comparedSystems: [String: [SystemHistoryPoint]] = [:]
    private var comparedInFlight: Set<String> = []
    private var comparedColors: [String: Int] = [:]
    private var enabledBeforeComparing: Set<String>?
    private let preferences: UserDefaults?

    init(now: Date = Date(), preferences: UserDefaults? = nil) {
        self.preferences = preferences
        let saved = preferences?.double(forKey: Self.spanDefaultsKey) ?? 0
        let duration =
            saved.isFinite && (20...90 * 86_400).contains(saved)
            ? saved : HistoryWindow.thirtyMinutes.seconds
        domain = now.addingTimeInterval(-duration)...now
    }

    var newestReading: Date? { system.last.map { $0.date.addingTimeInterval($0.bucketDuration) } }
    var span: TimeInterval { domain.upperBound.timeIntervalSince(domain.lowerBound) }
    var hasHistory: Bool { source?.hasHistory ?? !system.isEmpty }
    var usesRecordedHistory: Bool {
        hasHistory
            && (source?.isRecordingHistory ?? AppComponentsManager.loggingEnabledFromDefaults())
    }
    private var machineRecordingInterval: TimeInterval {
        source?.machineRecordingInterval ?? SamplerModel.configuredHighResInterval()
    }
    private var processRecordingInterval: TimeInterval {
        source?.processRecordingInterval ?? SamplerModel.configuredStandardResInterval()
    }
    var isComparing: Bool { !compared.isEmpty }
    /// A process belongs to one Mac, so only machine charts can be compared.
    var definitions: [ExplorerLaneDefinition] {
        isComparing ? ExplorerMetrics.all.filter { !$0.isProcess } : ExplorerMetrics.all
    }
    /// Every machine row on screen, whichever Mac it came from.
    private var visibleRows: [SystemHistoryPoint] {
        isComparing ? comparedSystems.values.flatMap { $0 } : system
    }

    func start(source: (any ExplorerSource)?, identities: [ProcessIdentity]) {
        self.source = source
        active = true
        setSelection(identities, reload: false)
        if followsLive { moveLiveEdge(Date()) }
        refresh()
        search()
        if cursor.pinned, let date = cursor.date { inspect(date) }
    }

    /// Points Explorer at another Mac. Nothing read from the previous one is
    /// kept, so one Mac's readings can never appear under another's name.
    func switchSource(to source: (any ExplorerSource)?, identities: [ProcessIdentity]) {
        self.source = source
        resetReadings()
        setSelection(identities, reload: false)
        if followsLive { moveLiveEdge(Date()) }
        rebuild(replacing: true)
        refresh()
        search()
    }

    func isReading(from other: (any ExplorerSource)?) -> Bool {
        source.map(ObjectIdentifier.init) == other.map(ObjectIdentifier.init)
    }

    private func resetReadings() {
        generation += 1
        searchGeneration += 1
        system = []
        histories = []
        searchResults = []
        selectedProcesses = []
        identities = []
        colors = [:]
        alertEvidence = []
        error = nil
        loadedAt = nil
        tailInFlight = false
        tailAsked = [:]
        tailAnswered = [:]
        lastLive = [:]
        tailFailed = false
        cursor.clear()
        clearObservation()
    }

    // MARK: Comparing Macs

    /// Shows one line for each Mac, or returns to one Mac when the list is
    /// empty. A Mac keeps its colour while it stays in the comparison.
    func compare(_ macs: [ComparedMac]) {
        let macs = Array(macs.prefix(RemoteMonitoring.comparisonLimit))
        guard !macs.isEmpty else {
            guard isComparing else { return }
            compared = []
            comparedSystems = [:]
            shares = [:]
            comparisonProblems = [:]
            comparedInFlight = []
            enabled = enabledBeforeComparing ?? enabled
            enabledBeforeComparing = nil
            focusedLaneID = nil
            return
        }
        if !isComparing {
            resetReadings()
            enabledBeforeComparing = enabled
            let machine = Set(ExplorerMetrics.all.filter { !$0.isProcess }.map(\.id))
            enabled = enabled.intersection(machine).union(["cpu", "gpu", "power"])
            selectedLaneID = "gpu"
            focusedLaneID = nil
            showsInspector = true
        }
        compared = macs
        let ids = Set(macs.map(\.id))
        comparedColors = comparedColors.filter { ids.contains($0.key) }
        for mac in macs where comparedColors[mac.id] == nil {
            let used = Set(comparedColors.values)
            comparedColors[mac.id] =
                ExplorerMetrics.palette.indices.first { !used.contains($0) } ?? 0
        }
        comparedSystems = comparedSystems.filter { ids.contains($0.key) }
        comparisonProblems = comparisonProblems.filter { ids.contains($0.key) }
        if followsLive { moveLiveEdge(Date()) }
        refresh()
    }

    func color(forMac id: String) -> Color {
        ExplorerMetrics.macPalette[comparedColors[id] ?? 0]
    }

    /// Fades every line but one Mac's while the pointer is over its name. The
    /// next name can be entered before the last one is left, so leaving only
    /// ends that Mac's own highlight.
    func highlight(_ mac: String, isOver: Bool) {
        guard isOver || highlightedMac == mac else { return }
        let id = isOver ? mac : nil
        guard id != highlightedMac else { return }
        highlightedMac = id
        needsRecolour = true
        rebuild(replacing: false)
    }

    func compareSeries(_ index: Int, in laneID: String) {
        comparedSeries[laneID] = index
        rebuild(replacing: true)
    }

    private func refreshComparison() {
        generation += 1
        let request = generation
        let requestedDomain = domain
        loading = true
        error = nil
        // No newest rows are asked for until the whole window has arrived.
        comparedInFlight = Set(compared.map(\.id))
        var waiting = compared.count
        for mac in compared {
            mac.source.loadExplorerWindow(domain: requestedDomain, identities: []) {
                [weak self] result in
                guard let self, self.active, request == self.generation else { return }
                waiting -= 1
                self.comparedInFlight.remove(mac.id)
                switch result {
                case .success(let data):
                    self.comparedSystems[mac.id] = data.system
                    self.comparisonProblems[mac.id] = nil
                    if self.followsLive { self.appendLive(from: mac) }
                case .failure(let error):
                    self.comparedSystems[mac.id] = []
                    self.comparisonProblems[mac.id] = error.localizedDescription
                }
                self.loadedAt = Date()
                self.lastRefresh = Date()
                // One slow or missing Mac must not hold up the others.
                self.loading = waiting > 0 && self.comparedSystems.values.allSatisfy(\.isEmpty)
                self.rebuild(replacing: true)
            }
        }
    }

    private func appendComparedTails() {
        for mac in compared {
            if let problem = mac.source.problem {
                note(problem, for: mac.id)
                continue
            }
            guard mac.source.hasHistory, mac.source.isRecordingHistory else {
                appendLive(from: mac)
                note(nil, for: mac.id)
                continue
            }
            if appendLiveEdge(
                from: mac.source, to: &comparedSystems[mac.id, default: []], key: mac.id)
            {
                note(nil, for: mac.id)
                continue
            }
            guard tailIsDue(mac.id), comparedInFlight.insert(mac.id).inserted else { continue }
            tailAsked[mac.id] = Date()
            let request = generation
            let last = comparedSystems[mac.id]?.last?.date ?? domain.lowerBound
            let start = min(
                domain.upperBound, max(domain.lowerBound, last.addingTimeInterval(-120)))
            mac.source.loadExplorerWindow(domain: start...domain.upperBound, identities: []) {
                [weak self] result in
                guard let self, request == self.generation else { return }
                self.comparedInFlight.remove(mac.id)
                guard self.active, self.followsLive else { return }
                switch result {
                case .success(let data):
                    var rows = self.comparedSystems[mac.id] ?? []
                    for row in data.system where row.date > (rows.last?.date ?? .distantPast) {
                        rows.append(row)
                    }
                    self.comparedSystems[mac.id] = rows
                    self.tailAnswered[mac.id] = Date()
                    self.comparisonProblems[mac.id] = nil
                    self.loadedAt = Date()
                case .failure(let error):
                    self.comparisonProblems[mac.id] = error.localizedDescription
                }
                self.rebuild(replacing: false)
            }
        }
        for id in comparedSystems.keys {
            comparedSystems[id]?.removeAll {
                $0.date.addingTimeInterval($0.bucketDuration) < domain.lowerBound
            }
        }
        rebuild(replacing: false)
    }

    private func note(_ problem: String?, for id: String) {
        if comparisonProblems[id] != problem { comparisonProblems[id] = problem }
    }

    private func appendLive(from mac: ComparedMac) {
        guard !(mac.source.hasHistory && mac.source.isRecordingHistory),
            let sample = mac.source.liveSystem,
            sample.timestamp > (comparedSystems[mac.id]?.last?.date ?? .distantPast)
        else { return }
        comparedSystems[mac.id, default: []].append(SystemHistoryPoint(sample: sample))
    }

    /// The average over the visible window, weighted by the time each reading
    /// stands for, so a Mac that records more often does not count for more.
    nonisolated static func average(
        _ rows: [SystemHistoryPoint], in domain: ClosedRange<Date>, gap: TimeInterval,
        value: (SystemHistoryPoint) -> Double?
    ) -> Double? {
        weighted(rows, in: domain, gap: gap, value: value)?.average
    }

    /// The same, with how many seconds of the window it covers.
    nonisolated private static func weighted(
        _ rows: [SystemHistoryPoint], in domain: ClosedRange<Date>, gap: TimeInterval,
        value: (SystemHistoryPoint) -> Double?
    ) -> (average: Double, seconds: Double)? {
        var total = 0.0
        var weight = 0.0
        for (index, row) in rows.enumerated() {
            guard let reading = value(row), reading.isFinite else { continue }
            let until =
                row.bucketDuration > 0
                ? row.date.addingTimeInterval(row.bucketDuration)
                : min(
                    index + 1 < rows.count ? rows[index + 1].date : domain.upperBound,
                    row.date.addingTimeInterval(gap))
            let span = min(until, domain.upperBound)
                .timeIntervalSince(max(row.date, domain.lowerBound))
            guard span > 0 else { continue }
            total += reading * span
            weight += span
        }
        return weight > 0 ? (total / weight, weight) : nil
    }

    func investigate(_ request: AlertInvestigation) {
        guard request.isValid else { return }
        followsLive = false
        let end = min(Date(), request.end)
        domain = min(request.start, end.addingTimeInterval(-20))...end
        alertEvidence = request.records ?? []
        focusedLaneID = nil
        showsInspector = true
        enabled = ExplorerMetrics.defaultIDs.union(["memory", "swap"])
        if request.kinds.contains(.swap) {
            selectedLaneID = "swap"
        } else if request.kinds.contains(.leak) || request.kinds.contains(.processCeiling) {
            selectedLaneID = "process.footprint"
        } else if request.kinds.contains(.thermalThrottle) {
            selectedLaneID = "thermalState"
            enabled.insert("thermalState")
        } else if request.kinds.contains(.highGPU) {
            selectedLaneID = "gpu"
            enabled.insert("gpu")
        } else if request.kinds.contains(.sustainedProcessCPU) {
            selectedLaneID = "process.cpu"
            enabled.insert("process.cpu")
        } else if request.kinds.contains(.highCPU) {
            selectedLaneID = "cpu"
        } else if request.kinds.contains(.lowDiskSpace) {
            selectedLaneID = "capacity"
            enabled.insert("capacity")
        } else {
            selectedLaneID = "pressure"
        }
        setSelection(request.identities, reload: false)
        cursor.pin(min(request.time, end))
        refresh()
        search()
        inspect(min(request.time, end))
    }

    func stop() {
        active = false
        generation += 1
        searchGeneration += 1
        observationGeneration += 1
        loading = false
        inspecting = false
        searchTask?.cancel()
        scrollZoomTask?.cancel()
        preparation?.cancel()
        preparationGeneration += 1
        preparing = false
        tailInFlight = false
    }

    func setSelection(_ selected: [ProcessIdentity], reload: Bool = true) {
        guard identities != selected else { return }
        identities = Array(selected.prefix(8))
        for identity in identities where colors[identity] == nil {
            let used = Set(identities.compactMap { colors[$0] })
            colors[identity] = (0..<8).first { !used.contains($0) } ?? colors.count % 8
        }
        colors = colors.filter { identities.contains($0.key) }
        let current = source?.displayProcesses ?? []
        for identity in identities where !selectedProcesses.contains(where: { $0.id == identity }) {
            if let process = current.first(where: { $0.id == identity }) {
                selectedProcesses.append(ExplorerProcess(sample: process))
            } else if let process = searchResults.first(where: { $0.id == identity }) {
                selectedProcesses.append(process)
            }
        }
        selectedProcesses.removeAll { !identities.contains($0.id) }
        if reload { refresh() }
    }

    /// Makes sure a chart is on screen, not behind a focused one.
    func showLane(_ id: String) {
        focusedLaneID = nil
        guard !enabled.contains(id) else { return }
        toggleLane(id)
    }

    func toggleLane(_ id: String) {
        if enabled.contains(id) { enabled.remove(id) } else { enabled.insert(id) }
        rebuild(replacing: true)
    }

    func preset(_ group: ExplorerSourceGroup?) {
        enabled =
            group.map { group in Set(definitions.filter { $0.group == group }.map(\.id)) }
            ?? ExplorerMetrics.defaultIDs
        focusedLaneID = nil
        rebuild(replacing: true)
    }

    func chooseWindow(_ window: HistoryWindow) {
        alertEvidence = []
        let end = followsLive ? Date() : domain.upperBound
        domain = end.addingTimeInterval(-window.seconds)...end
        preferences?.set(window.seconds, forKey: Self.spanDefaultsKey)
        cursor.clear()
        clearObservation()
        refresh()
        search()
    }

    func showTime(_ date: Date) {
        alertEvidence = []
        followsLive = false
        let duration = span
        let end = min(Date(), date.addingTimeInterval(duration / 2))
        domain = end.addingTimeInterval(-duration)...end
        cursor.pin(date)
        refresh()
        search()
        inspect(date)
    }

    func pan(_ direction: Double) {
        alertEvidence = []
        followsLive = false
        let duration = span
        let end = min(Date(), domain.upperBound.addingTimeInterval(duration * direction))
        domain = end.addingTimeInterval(-duration)...end
        cursor.clear()
        clearObservation()
        refresh()
        search()
    }

    func zoom(_ factor: Double, anchorFraction: Double? = nil) {
        guard factor.isFinite, factor > 0, anchorFraction?.isFinite ?? true else { return }
        if followsLive, anchorFraction == nil, cursor.date == nil {
            // Nothing else is being looked at, so now stays at the edge.
            let duration = min(90 * 86_400, max(20, span * factor))
            let now = Date()
            domain = now.addingTimeInterval(-duration)...now
            preferences?.set(duration, forKey: Self.spanDefaultsKey)
            refresh()
            search()
            return
        }
        followsLive = false
        let fraction = min(max(anchorFraction ?? 0.5, 0), 1)
        let anchor =
            anchorFraction == nil
            ? (cursor.date ?? domain.lowerBound.addingTimeInterval(span / 2))
            : domain.lowerBound.addingTimeInterval(span * fraction)
        let resolution = max(
            visibleRows.map(\.bucketDuration).max() ?? 0,
            histories.flatMap(\.points).map(\.duration).max() ?? 0)
        let duration = min(90 * 86_400, max(20, resolution, span * factor))
        let end = min(Date(), anchor.addingTimeInterval(duration * (1 - fraction)))
        domain = end.addingTimeInterval(-duration)...end
        preferences?.set(duration, forKey: Self.spanDefaultsKey)
        if anchorFraction != nil {
            generation += 1
            preparationGeneration += 1
            preparation?.cancel()
            preparing = false
            needsChartReplacement = true
            searchGeneration += 1
            searchTask?.cancel()
            scrollZoomTask?.cancel()
            for lane in lanes {
                var model = lane.feed.model
                model.xDomain = domain
                model.statisticsInterval = ChartStatistics.interval(
                    span: duration, minimum: resolution)
                lane.feed.publish(model, replacingHistory: true)
            }
            guard active, source != nil || isComparing else { return }
            loading = true
            let request = generation
            let task = DispatchWorkItem { [weak self] in
                guard let self, self.active, request == self.generation else { return }
                self.refresh()
                self.search()
            }
            scrollZoomTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: task)
            return
        }
        refresh()
        search()
    }

    func toggleLive() {
        followsLive.toggle()
        if followsLive {
            alertEvidence = []
            cursor.clear()
            clearObservation()
            moveLiveEdge(Date())
            refresh()
            search()
        }
    }

    func inspect(_ date: Date) {
        followsLive = false
        cursor.pin(date)
        observationTime = date
        observations = []
        machineRecord = nil
        observationGeneration += 1
        let request = observationGeneration
        awaitsScan = false
        guard !isComparing, let source else { return }
        if !usesRecordedHistory, let snapshot = source.latest,
            snapshot.system.timestamp <= date,
            date.timeIntervalSince(snapshot.system.timestamp)
                <= max(60, processRecordingInterval)
        {
            observations = snapshot.processes.map {
                ExplorerProcessObservation(
                    process: ExplorerProcess(sample: $0), point: ExplorerProcessPoint(sample: $0))
            }.sorted { ($0.point.values[.cpu] ?? 0) > ($1.point.values[.cpu] ?? 0) }
            return
        }
        inspecting = true
        loadObservations(at: date, from: source, request: request)
        source.loadExplorerMachineRecordAt(date) { [weak self] result in
            guard let self, request == self.observationGeneration, self.active else { return }
            switch result {
            case .success(let record): self.machineRecord = record
            case .failure(let error): self.error = error.localizedDescription
            }
        }
    }

    /// A scan says what happened since the one before it, so the scan that
    /// explains a moment just past may not have been made yet. Asks again
    /// until it has, or is clearly not coming.
    private func loadObservations(
        at date: Date, from source: any ExplorerSource, request: Int
    ) {
        source.loadExplorerProcessesAt(date) { [weak self] result in
            guard let self, request == self.observationGeneration, self.active else { return }
            self.inspecting = false
            switch result {
            case .success(let rows): self.observations = rows
            case .failure(let error):
                self.awaitsScan = false
                self.error = error.localizedDescription
                return
            }
            let newest = self.observations.map(\.point.date).max() ?? .distantPast
            let patience = min(150, source.processRecordingInterval * 1.5 + 5)
            self.awaitsScan =
                source.isRecordingHistory && newest < date
                && Date().timeIntervalSince(date) < patience
            guard self.awaitsScan else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, request == self.observationGeneration, self.active else { return }
                self.loadObservations(at: date, from: source, request: request)
            }
        }
    }

    private func clearObservation() {
        awaitsScan = false
        observationGeneration += 1
        observations = []
        observationTime = nil
        machineRecord = nil
        inspecting = false
    }

    func unpinTime() {
        cursor.clear()
        clearObservation()
    }

    func stepCursor(_ direction: Double) {
        let rows = visibleRows
        let step = max(
            1, rows.map(\.bucketDuration).max() ?? 0, machineRecordingInterval)
        let current = cursor.date ?? domain.upperBound
        let dates = rows.map(\.date) + histories.flatMap { $0.points.map(\.date) }
        let next =
            direction > 0
            ? dates.filter { $0 > current }.min() : dates.filter { $0 < current }.max()
        let date = next ?? current.addingTimeInterval(step * direction)
        if domain.contains(date) { inspect(date) } else { showTime(date) }
    }

    func refresh() {
        liveAppended = 0
        scrollZoomTask?.cancel()
        scrollZoomTask = nil
        if active, isComparing { return refreshComparison() }
        guard active, let source else { return }
        generation += 1
        let request = generation
        let requestedDomain = domain
        let ids = identities
        loading = true
        error = nil
        source.loadExplorerWindow(domain: requestedDomain, identities: ids) { [weak self] result in
            guard let self, self.active, request == self.generation else { return }
            self.loading = false
            switch result {
            case .success(let data):
                let resolution = max(
                    data.system.map(\.bucketDuration).max() ?? 0,
                    data.processes.flatMap(\.points).map(\.duration).max() ?? 0)
                if !self.followsLive, resolution > self.span {
                    let start =
                        floor(self.domain.lowerBound.timeIntervalSince1970 / resolution)
                        * resolution
                    let end =
                        ceil(self.domain.upperBound.timeIntervalSince1970 / resolution) * resolution
                    self.domain =
                        Date(
                            timeIntervalSince1970: start)...Date(
                            timeIntervalSince1970: max(start + resolution, end))
                    self.refresh()
                    return
                }
                self.sourceTier = data.granularity
                self.system = data.system
                self.histories = data.processes
                self.selectedProcesses = ids.compactMap { identity in
                    data.processes.first(where: { $0.process.id == identity })?.process
                        ?? self.selectedProcesses.first(where: { $0.id == identity })
                }
                self.loadedAt = Date()
                self.lastRefresh = Date()
                if self.followsLive, !self.usesRecordedHistory { self.appendLive() }
                self.rebuild(replacing: true)
            case .failure(let error): self.error = error.localizedDescription
            }
        }
    }

    func search(debounce: Bool = false) {
        searchTask?.cancel()
        searchGeneration += 1
        let request = searchGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.isComparing, let source = self.source else {
                return
            }
            source.searchExplorerProcesses(domain: self.domain, query: self.processQuery) {
                [weak self] result in
                guard let self, self.active, request == self.searchGeneration else { return }
                switch result {
                case .success(let rows):
                    var merged = rows
                    if self.followsLive {
                        let live = source.displayProcesses.filter { sample in
                            self.processQuery.isEmpty
                                || sample.labeledName.localizedCaseInsensitiveContains(
                                    self.processQuery)
                                || String(sample.pid).contains(self.processQuery)
                        }
                        for sample in live where !merged.contains(where: { $0.id == sample.id }) {
                            merged.append(ExplorerProcess(sample: sample))
                        }
                    }
                    self.searchResults = merged.sorted { $0.lastSeen > $1.lastSeen }
                case .failure(let error): self.error = error.localizedDescription
                }
            }
        }
        searchTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (debounce ? 0.25 : 0), execute: task)
    }

    func tick() {
        // Below a second, redrawing more often than a reading moves the line by
        // about a pixel costs energy and shows nothing.
        let step = min(1, max(0.2, span / 1500)) * 0.9
        guard active, followsLive, Date().timeIntervalSince(lastTick) >= step else { return }
        lastTick = Date()
        moveLiveEdge(Date())
        if isComparing {
            appendComparedTails()
        } else if usesRecordedHistory {
            let live = source.map { appendLiveEdge(from: $0, to: &system, key: "") } ?? false
            if live {
                if tailFailed {
                    tailFailed = false
                    error = nil
                }
                system.removeAll { $0.date < domain.lowerBound }
                rebuild(replacing: false)
            }
            if !live || !identities.isEmpty { appendRecordedTail() }
        } else {
            appendLive()
            rebuild(replacing: false)
        }
        if Date().timeIntervalSince(lastRefresh) >= 30 {
            lastRefresh = Date()
            search()
        }
    }

    private func tailIsDue(_ key: String) -> Bool {
        Date().timeIntervalSince(tailAsked[key] ?? .distantPast) >= 1.8
    }

    /// Adds the newest reading straight from memory, so a chart can move faster
    /// than the Mac saves. Returns false when saved rows are needed instead: the
    /// chosen rate is no faster than saving, or readings are missing between
    /// the last row and now.
    private func appendLiveEdge(
        from source: any ExplorerSource, to rows: inout [SystemHistoryPoint], key: String
    ) -> Bool {
        let interval = source.machineRecordingInterval
        guard refreshInterval() < interval, let sample = source.liveSystem, let last = rows.last
        else { return false }
        // An average already covers the time up to its end.
        let missing = sample.timestamp.timeIntervalSince(last.date) - last.bucketDuration
        // A hole is filled from saved rows before anything newer is added, or
        // they would arrive too late to go in. Saved rows can have the same
        // hole, if that Mac was asleep, so one answer is enough.
        let answered = Date().timeIntervalSince(tailAnswered[key] ?? .distantPast) < 10
        // Once live, even a short break is a hole: the Mac may have recorded
        // while it could not be reached.
        let usual =
            lastLive[key] == last.date ? max(2.5, refreshInterval() * 4) : interval * 2.5
        guard missing <= min(usual, interval * 2.5) || answered else { return false }
        guard missing > 0 else { return true }
        rows.append(SystemHistoryPoint(sample: sample))
        lastLive[key] = sample.timestamp
        // Every reading is kept, or a spike would show and then vanish. After
        // hours of that, saved rows take over.
        liveAppended += 1
        if liveAppended > 20_000 {
            liveAppended = 0
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        return true
    }

    private func appendRecordedTail() {
        guard !loading, !tailInFlight, tailIsDue(""), let source else { return }
        tailInFlight = true
        tailAsked[""] = Date()
        let request = generation
        let end = domain.upperBound
        let start = min(
            end,
            max(
                domain.lowerBound,
                (system.last?.date ?? domain.lowerBound).addingTimeInterval(-120)))
        source.loadExplorerWindow(domain: start...end, identities: identities) {
            [weak self] result in
            guard let self else { return }
            self.tailInFlight = false
            guard self.active, self.followsLive, request == self.generation else { return }
            switch result {
            case .success(let data):
                self.mergeRecordedTail(data)
                self.tailAnswered[""] = Date()
                self.tailFailed = false
                self.error = nil
                self.loadedAt = Date()
                self.rebuild(replacing: false)
            case .failure(let error):
                self.tailFailed = true
                self.error = error.localizedDescription
            }
        }
    }

    func mergeRecordedTail(_ data: ExplorerWindowData) {
        for point in data.system where point.date > (system.last?.date ?? .distantPast) {
            system.append(point)
        }
        system.removeAll { $0.date.addingTimeInterval($0.bucketDuration) < domain.lowerBound }
        for history in data.processes where identities.contains(history.process.id) {
            if let index = histories.firstIndex(where: { $0.process.id == history.process.id }) {
                for point in history.points
                where point.date > (histories[index].points.last?.date ?? .distantPast) {
                    histories[index].points.append(point)
                }
            } else {
                histories.append(history)
            }
        }
        for index in histories.indices {
            histories[index].points.removeAll {
                $0.date.addingTimeInterval($0.duration) < domain.lowerBound
            }
        }
    }

    func seed(_ data: ExplorerWindowData, selected: [ExplorerProcess], enabled: Set<String>) {
        domain = data.domain
        sourceTier = data.granularity
        system = data.system
        histories = data.processes
        selectedProcesses = selected
        identities = selected.map(\.id)
        self.enabled = enabled
        followsLive = false
        loadedAt = Date()
        for (index, identity) in identities.enumerated() { colors[identity] = index % 8 }
        rebuild(replacing: true, synchronously: true)
    }

    /// Opens on exactly the charts, period and apps an Ask answer linked to.
    /// A period that ends now keeps following live; an earlier one holds still.
    func focus(_ link: AskChartLink) {
        let known = Set(definitions.map(\.id))
        let lanes = link.laneIDs.filter { known.contains($0) }
        guard !lanes.isEmpty, link.end > link.start else { return }
        let now = Date()
        followsLive = abs(link.end.timeIntervalSince(now)) < 120
        let end = followsLive ? now : min(now, link.end)
        // Whole minutes, so the span control reads "15 min", not "15.427 min".
        let minutes = max(5, (end.timeIntervalSince(link.start) / 60).rounded())
        domain = end.addingTimeInterval(-minutes * 60)...end
        alertEvidence = []
        focusedLaneID = nil
        showsInspector = false
        enabled = Set(lanes)
        selectedLaneID = lanes[0]
        cursor.clear()
        setSelection(link.processes, reload: false)
        loadedAt = Date()
        for (index, identity) in identities.enumerated() { colors[identity] = index % 8 }
        rebuild(replacing: true, synchronously: true)
        refresh()
    }

    func color(for identity: ProcessIdentity) -> Color {
        ExplorerMetrics.palette[colors[identity] ?? 0]
    }

    private func moveLiveEdge(_ date: Date) {
        let duration = span
        let moved = date.timeIntervalSince(domain.upperBound)
        domain = date.addingTimeInterval(-duration)...date
        cursor.follow(by: moved)
    }

    private func appendLive() {
        guard let source else { return }
        if let sample = source.liveSystem, sample.timestamp > (system.last?.date ?? .distantPast) {
            system.append(SystemHistoryPoint(sample: sample))
        }
        system.removeAll { $0.date < domain.lowerBound }
        for sample in source.latest?.processes ?? [] where identities.contains(sample.id) {
            if let index = histories.firstIndex(where: { $0.process.id == sample.id }) {
                if sample.timestamp > (histories[index].points.last?.date ?? .distantPast) {
                    var point = ExplorerProcessPoint(sample: sample)
                    let hasCurrentRun = histories[index].points.contains {
                        $0.startsNewRun || $0.date >= sample.startTime
                            || ($0.duration > 0
                                && $0.date.addingTimeInterval($0.duration) > sample.startTime)
                    }
                    if !histories[index].points.isEmpty, !hasCurrentRun {
                        point.startsNewRun = true
                    }
                    histories[index].points.append(point)
                    histories[index].points.removeAll { $0.date < domain.lowerBound }
                }
            } else {
                histories.append(
                    ExplorerProcessHistory(
                        process: ExplorerProcess(sample: sample),
                        points: [ExplorerProcessPoint(sample: sample)]))
            }
        }
    }

    private func rebuild(replacing: Bool, synchronously: Bool = false) {
        preparation?.cancel()
        preparationGeneration += 1
        let request = preparationGeneration
        needsChartReplacement = needsChartReplacement || replacing
        if replacing { preparing = true }
        let definitions = definitions.filter { enabled.contains($0.id) }
        let system = system
        let histories = histories
        let identities = identities
        let domain = domain
        let colors = Dictionary(uniqueKeysWithValues: identities.map { ($0, color(for: $0)) })
        let fullScale = fullScaleLaneIDs
        let highResolution = machineRecordingInterval
        let standardResolution = processRecordingInterval
        let highlighted = compared.contains { $0.id == highlightedMac } ? highlightedMac : nil
        let comparison = compared.map { mac in
            Comparison(
                id: mac.id, name: mac.name, chip: mac.chip,
                color: color(forMac: mac.id)
                    .opacity(highlighted == nil || highlighted == mac.id ? 1 : 0.18),
                rows: comparedSystems[mac.id] ?? [],
                interval: mac.source.isRecordingHistory ? mac.source.machineRecordingInterval : 5)
        }
        let comparedSeries = comparedSeries
        if comparison.isEmpty, !shares.isEmpty { shares = [:] }
        let needsShares =
            !comparison.isEmpty
            && (needsChartReplacement || Date().timeIntervalSince(sharesComputed) >= 0.9)
        let publish:
            @MainActor ([(ExplorerLaneDefinition, TrendModel)], [String: [ComparedShare]]?) -> Void =
                {
                    [weak self] models, shares in
                    guard let self, request == self.preparationGeneration else { return }
                    if let shares {
                        self.sharesComputed = Date()
                        self.shares = shares
                    }
                    self.publish(
                        models, replacing: self.needsChartReplacement, fullScale: fullScale)
                    self.needsChartReplacement = false
                    self.preparing = false
                }
        if synchronously {
            publish(
                Self.prepare(
                    definitions: definitions, system: system, histories: histories,
                    identities: identities, colors: colors, domain: domain, fullScale: fullScale,
                    highResolution: highResolution, standardResolution: standardResolution,
                    comparison: comparison, comparedSeries: comparedSeries), nil)
        } else {
            let work = DispatchWorkItem {
                let models = Self.prepare(
                    definitions: definitions, system: system, histories: histories,
                    identities: identities, colors: colors, domain: domain, fullScale: fullScale,
                    highResolution: highResolution, standardResolution: standardResolution,
                    comparison: comparison, comparedSeries: comparedSeries)
                let shares =
                    needsShares
                    ? Self.shares(
                        definitions: definitions, comparison: comparison, series: comparedSeries,
                        domain: domain) : nil
                DispatchQueue.main.async { publish(models, shares) }
            }
            preparation = work
            preparationQueue.async(execute: work)
        }
    }

    /// One Mac's rows, copied for the preparation queue.
    private struct Comparison {
        var id: String
        var name: String
        var chip: String
        var color: Color
        var rows: [SystemHistoryPoint]
        var interval: TimeInterval
    }

    nonisolated private static func field(
        of fields: [ExplorerSystemField], lane: String, series: [String: Int]
    ) -> ExplorerSystemField? {
        fields.indices.contains(series[lane] ?? 0) ? fields[series[lane] ?? 0] : fields.first
    }

    nonisolated private static func shares(
        definitions: [ExplorerLaneDefinition], comparison: [Comparison], series: [String: Int],
        domain: ClosedRange<Date>
    ) -> [String: [ComparedShare]] {
        var result: [String: [ComparedShare]] = [:]
        for definition in definitions {
            guard case .system(let fields) = definition.source,
                let field = field(of: fields, lane: definition.id, series: series)
            else { continue }
            // A state is not a quantity, so it has no average.
            if case .thermalState = definition.unit { continue }
            var convert: (Double) -> Double = { $0 }
            if case .celsius = definition.unit { convert = TemperatureFormat.converter() }
            result[definition.id] = comparison.map { mac in
                let gap = ChartGap.threshold(expectedSpacing: max(5, mac.interval))
                let known = weighted(mac.rows, in: domain, gap: gap, value: field.value)
                return ComparedShare(
                    id: mac.id, name: mac.name, chip: mac.chip,
                    average: known.map { convert($0.average) },
                    gpuWatts: definition.id == "gpu"
                        ? average(mac.rows, in: domain, gap: gap, value: { $0.gpuPowerWatts })
                        : nil,
                    coverage: min(
                        1,
                        (known?.seconds ?? 0)
                            / max(1, domain.upperBound.timeIntervalSince(domain.lowerBound))))
            }
        }
        return result
    }

    nonisolated private static func prepare(
        definitions: [ExplorerLaneDefinition], system: [SystemHistoryPoint],
        histories: [ExplorerProcessHistory],
        identities: [ProcessIdentity], colors: [ProcessIdentity: Color], domain: ClosedRange<Date>,
        fullScale: Set<String>, highResolution: Double, standardResolution: Double,
        comparison: [Comparison] = [], comparedSeries: [String: Int] = [:]
    ) -> [(ExplorerLaneDefinition, TrendModel)] {
        let sourceWidth = max(
            system.map(\.bucketDuration).max() ?? 0,
            comparison.flatMap(\.rows).map(\.bucketDuration).max() ?? 0,
            histories.flatMap(\.points).map(\.duration).max() ?? 0)
        let interval = ChartStatistics.interval(
            span: domain.upperBound.timeIntervalSince(domain.lowerBound), minimum: sourceWidth)
        // One threshold for the chart, so the Mac that records least often is
        // not drawn as all gaps.
        let gap = ChartGap.threshold(
            expectedSpacing: max(5, comparison.map(\.interval).max() ?? highResolution))
        var result: [(ExplorerLaneDefinition, TrendModel)] = []
        for definition in definitions {
            var model = TrendModel()
            model.xDomain = domain
            model.statisticsInterval = interval
            model.gapThreshold = gap
            model.showsTimeAxis = true
            model.leftGutter = 66
            model.yFormat = definition.unit.format
            model.detailFormat = definition.unit.format
            model.valueUnit = definition.unit.symbol
            if case .index = definition.unit { model.yFormat = { String(format: "%.0f", $0) } }
            if case .thermalState = definition.unit {
                model.discrete = true
                model.yTicks = [0, 1, 2, 3]
            }
            model.yDomain = definition.fixedDomain
            model.statisticsNote = definition.note
            model.accessibilityLabel = definition.title
            switch definition.source {
            case .system(let fields):
                var convert: ((Double) -> Double)?
                if case .celsius = definition.unit { convert = TemperatureFormat.converter() }
                if !comparison.isEmpty {
                    let index = comparedSeries[definition.id] ?? 0
                    let field = fields[fields.indices.contains(index) ? index : 0]
                    model.series = comparison.map { mac in
                        TrendSurfaceSeries(
                            column: field.column(
                                mac.rows, interval: mac.interval, convert: convert),
                            color: mac.color,
                            name: mac.name)
                    }
                    break
                }
                model.series = fields.map { field in
                    TrendSurfaceSeries(
                        column: field.column(system, interval: highResolution, convert: convert),
                        color: field.color,
                        name: field.name)
                }
            case .process(let metric):
                model.gapThreshold = max(60, standardResolution) * 1.5
                model.series = identities.compactMap { identity -> TrendSurfaceSeries? in
                    guard let history = histories.first(where: { $0.process.id == identity }) else {
                        return nil
                    }
                    let column = ExplorerMetrics.processColumn(history.points, metric: metric)
                    return TrendSurfaceSeries(
                        column: column, color: colors[identity] ?? .blue,
                        name: t("%1$@ · PID %2$@", history.process.name, String(identity.pid)))
                }
            }
            if case .celsius = definition.unit {
                let values = model.series.flatMap {
                    Array($0.column.values) + Array($0.column.highs ?? [])
                }.filter(\.isFinite)
                if let minimum = values.min(), let maximum = values.max() {
                    model.yDomain = roundTemperatures(
                        ChartDomain.fitted(
                            min: minimum, max: maximum, minimumSpan: 30, padding: 5, floor: 0))
                } else {
                    model.yDomain = TemperatureFormat.display(20)...TemperatureFormat.display(100)
                }
            }
            if model.yDomain == nil {
                let fit = LiveChartGeometry.outlierCeiling(
                    peaks: samplePeaks(model.series),
                    // An idle disk's axis would otherwise read 0, 0, 1, 1, 1 B/s.
                    minimum: definition.unit.isBinary ? 1024 : 1,
                    binary: definition.unit.isBinary)
                model.outlierPeak = fit.outlierPeak
                model.yDomain =
                    0...(fullScale.contains(definition.id) ? fit.fullCeiling : fit.ceiling)
            }
            result.append((definition, model))
        }
        return result
    }

    /// Widened so that each quarter of the axis is a multiple of five degrees.
    nonisolated static func roundTemperatures(_ domain: ClosedRange<Double>) -> ClosedRange<Double>
    {
        let low = (domain.lowerBound / 10).rounded(.down) * 10
        var high = (domain.upperBound / 10).rounded(.up) * 10
        if Int(high - low) % 20 != 0 { high += 10 }
        return low...high
    }

    /// Each sample's highest scaled value across a lane's series: its band top
    /// where it has one, else the value itself.
    nonisolated private static func samplePeaks(_ series: [TrendSurfaceSeries]) -> [Double] {
        var peaks: [Double] = []
        peaks.reserveCapacity(series.reduce(0) { $0 + $1.column.values.count })
        for s in series {
            let values = s.column.values
            let highs = s.column.highs.map(Array.init)
            for (offset, value) in values.enumerated() {
                var peak = value
                if let highs, offset < highs.count, highs[offset].isFinite {
                    peak = peak.isFinite ? max(peak, highs[offset]) : highs[offset]
                }
                peaks.append(peak * s.scale)
            }
        }
        return peaks
    }

    func toggleFullScale(_ laneID: String) {
        if fullScaleLaneIDs.remove(laneID) == nil { fullScaleLaneIDs.insert(laneID) }
        rebuild(replacing: false)
    }

    private func publish(
        _ models: [(ExplorerLaneDefinition, TrendModel)], replacing: Bool, fullScale: Set<String>
    ) {
        var result: [ExplorerLane] = []
        for (definition, prepared) in models {
            var model = prepared
            let feed = feeds[definition.id] ?? TrendFeed()
            // A scale switch must be free to shrink the axis, so it skips the
            // grow-only union that keeps a live axis steady.
            let rescaled =
                fullScale.contains(definition.id) != publishedFullScale.contains(definition.id)
            if !replacing, !rescaled, definition.fixedDomain == nil,
                let previous = feed.model.yDomain
            {
                let next = model.yDomain ?? previous
                model.yDomain =
                    min(
                        previous.lowerBound, next.lowerBound)...max(
                        previous.upperBound, next.upperBound)
                // Two round axes together can have quarters that are not.
                if case .celsius = definition.unit {
                    model.yDomain = model.yDomain.map(Self.roundTemperatures)
                }
            }
            feed.publish(model, replacingHistory: replacing || needsRecolour)
            feeds[definition.id] = feed
            result.append(ExplorerLane(definition: definition, feed: feed))
        }
        needsRecolour = false
        publishedFullScale = fullScale
        revision += 1
        let order = [
            "cpu", "process.cpu", "pressure", "memory", "process.footprint", "network",
            "process.network",
            "disk", "process.diskRead", "process.diskWrite", "gpu", "process.gpu", "die",
        ]
        lanes = result.sorted { first, second in
            let firstRank =
                order.firstIndex(of: first.id)
                ?? (order.count + (result.firstIndex(where: { $0.id == first.id }) ?? 0))
            let secondRank =
                order.firstIndex(of: second.id)
                ?? (order.count + (result.firstIndex(where: { $0.id == second.id }) ?? 0))
            return firstRank < secondRank
        }
    }

    /// The value to show beside a series: at `date`, or its newest one.
    static func reading(
        _ series: TrendSurfaceSeries, at date: Date?, model: TrendModel
    ) -> ExplorerReading {
        let freshness = model.gapThreshold ?? 15
        if let date { return reading(series, at: date, freshness: freshness) }
        let column = series.column
        guard let last = column.times.last, let end = model.xDomain?.upperBound else {
            return ExplorerReading(sourceDuration: 0)
        }
        // The newest average ends before now, so it is let run a little late.
        let duration = column.durations?.last ?? 0
        guard
            end.timeIntervalSinceReferenceDate - (last + duration) <= max(freshness, duration * 1.5)
        else { return ExplorerReading(sourceDuration: duration) }
        return reading(
            series, at: Date(timeIntervalSinceReferenceDate: last), freshness: freshness)
    }

    static func reading(
        _ series: TrendSurfaceSeries, at date: Date, freshness: Double
    ) -> ExplorerReading {
        let column = series.column
        let target = date.timeIntervalSinceReferenceDate
        var low = 0
        var high = column.count
        while low < high {
            let middle = (low + high) / 2
            if column.times[column.times.startIndex + middle] <= target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return ExplorerReading(sourceDuration: 0) }
        let index = low - 1
        let time = column.times[column.times.startIndex + index]
        let duration = column.durations.map { $0[$0.startIndex + index] } ?? 0
        let coverage = duration > 0 ? duration : freshness
        guard target - time <= coverage, duration == 0 || target < time + duration else {
            return ExplorerReading(sourceDuration: duration)
        }
        func number(_ values: ArraySlice<Double>?) -> Double? {
            guard let values else { return nil }
            let value = values[values.startIndex + index] * series.scale
            return value.isFinite ? value : nil
        }
        let value = number(column.values)
        return ExplorerReading(
            value: value, minimum: number(column.lows), maximum: number(column.highs),
            observedAt: Date(timeIntervalSinceReferenceDate: time), sourceDuration: duration)
    }
}
