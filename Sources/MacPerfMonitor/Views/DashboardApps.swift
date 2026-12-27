import Combine
import MacPerfMonitorCore
import SwiftUI

/// One app with everything working for it, or a single process, and what it is
/// using right now.
struct AppUse: Identifiable, Equatable {
    /// The app's own identity for a group, so opening it shows the same total.
    var id: ProcessIdentity
    var name: String
    var path: String?
    var count: Int
    /// Percent of one core.
    var cpu: Double
    var gpu: Double
    var memory: UInt64
    var disk: Double

    init(group: AppGroup) {
        self.init(group.total, count: group.members.count)
        id = group.identity
    }

    init(_ sample: ProcessSample, count: Int = 1) {
        id = sample.id
        name = count > 1 ? sample.name : sample.labeledName
        path = sample.executablePath
        self.count = count
        cpu = sample.cpuPercent
        gpu = sample.gpuPercent ?? 0
        memory = sample.physFootprint
        disk = sample.diskReadBytesPerSec + sample.diskWriteBytesPerSec
    }
}

enum AppUseMetric: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, disk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpu: return t("CPU")
        case .gpu: return t("GPU")
        case .memory: return t("Memory")
        case .disk: return t("Disk")
        }
    }

    /// The recorded ranking for a range, where there is one.
    var recorded: ConsumerMetric? {
        switch self {
        case .cpu: return .averageCPU
        case .gpu: return nil
        case .memory: return .averageFootprint
        case .disk: return .averageDisk
        }
    }

    func value(_ app: AppUse) -> Double {
        switch self {
        case .cpu: return app.cpu
        case .gpu: return app.gpu
        case .memory: return Double(app.memory)
        case .disk: return app.disk
        }
    }

    func value(_ row: ProcessConsumer) -> Double {
        switch self {
        case .cpu: return row.averageCPU
        case .gpu: return 0
        case .memory: return Double(row.averageFootprint)
        case .disk: return row.averageDisk
        }
    }

    func format(_ value: Double) -> String {
        switch self {
        case .cpu, .gpu: return String(format: "%.1f%%", value)
        case .memory: return ByteFormat.string(UInt64(max(0, value)))
        case .disk: return ByteFormat.rate(value)
        }
    }

    /// Below this a row would only say "nothing".
    var floor: Double { self == .disk ? 1024 : self == .memory ? 1 : 0.05 }
}

/// The apps in use now and the page's health line, both worked out from the
/// process list. They refresh every two seconds at most: a ranking that moves
/// faster than that cannot be read.
final class DashboardNow: ObservableObject {
    /// Nil until processes have been read once. Not published: only the list
    /// follows it, and it draws itself.
    private(set) var apps: [AppUse]?
    private var appObservers: [UUID: () -> Void] = [:]
    @Published private(set) var health = MacHealth()

    private var cpu = SustainedLoad()
    private var gpu = SustainedLoad()
    private var pressure = SustainedLoad()
    /// The last few seconds, about as long as a process reading covers, so an
    /// app's share is taken of the same moment.
    private var recent: [(date: Date, cpu: Double, gpu: Double?)] = []
    private var limits = AlertConfig.default
    private var last = Date.distantPast
    private var refreshed = Date.distantPast
    static let interval: TimeInterval = 1.9
    private static let shareWindow: TimeInterval = 6

    func observeApps(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        appObservers[id] = handler
        return id
    }

    func stopObservingApps(_ id: UUID) {
        appObservers.removeValue(forKey: id)
    }

    /// Takes every reading made since the last call, not only the newest: the
    /// page may redraw once a minute, and the alerts judge each reading. The
    /// first call takes the last minute, so the line has an answer at once.
    func add(_ history: some BidirectionalCollection<SystemSample>, limits: AlertConfig? = nil) {
        if let limits { self.limits = limits }
        guard let newest = history.last?.timestamp else { return }
        if newest < last {
            // The clock went back: what came before cannot be compared.
            cpu = SustainedLoad()
            gpu = SustainedLoad()
            pressure = SustainedLoad()
            recent = []
            last = newest.addingTimeInterval(-0.001)
        }
        let start = max(last, newest.addingTimeInterval(-60))
        for system in history.reversed().prefix(while: { $0.timestamp > start }).reversed() {
            add(system)
        }
    }

    private func add(_ system: SystemSample) {
        add(
            system.timestamp, cpu: system.cpuLoad * 100, gpu: system.gpuUtilization,
            pressure: system.pressureSampleValid == false
                ? nil : Double(system.pressureLevel.rawValue))
    }

    private func add(_ date: Date, cpu load: Double, gpu use: Double?, pressure level: Double?) {
        guard date > last else { return }
        last = date
        let gap = max(30, min(120, SamplerModel.configuredHighResInterval() * 3))
        cpu.add(
            load, at: date, limit: Double(limits.highCPUThresholdPercent), maximumGap: gap)
        gpu.add(use, at: date, limit: Double(limits.highGPUThresholdPercent), maximumGap: gap)
        pressure.add(
            level, at: date, limit: Double(PressureLevel.warning.rawValue), maximumGap: gap)
        recent.append((date, load, use))
        recent.removeAll { $0.date < date.addingTimeInterval(-Self.shareWindow) }
    }

    func refresh(
        processes: [ProcessSample], system: SystemSample?, limits: AlertConfig, now: Date = Date(),
        force: Bool = false
    ) {
        guard force || now.timeIntervalSince(refreshed) >= Self.interval else { return }
        refreshed = now
        self.limits = limits
        let (groups, loose) = AppGrouping.group(processes)
        let all = groups.map(AppUse.init(group:)) + loose.map { AppUse($0) }
        if !all.isEmpty, all != apps {
            apps = all
            for observer in appObservers.values { observer() }
        }

        func mean(_ values: [Double]) -> Double {
            values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        }
        func top(_ metric: AppUseMetric, of whole: Double) -> MacHealth.User? {
            guard whole > 0, let app = all.max(by: { metric.value($0) < metric.value($1) }),
                metric.value(app) > 0
            else { return nil }
            return .init(name: app.name, identity: app.id, share: metric.value(app) / whole)
        }
        let cores = Double(max(1, CPUTopology.current.logicalCores))
        // Of what the GPU did, not of what could be traced to a process: a small
        // app must not be blamed for work nobody was named for.
        let gpuWhole = max(mean(recent.compactMap(\.gpu)), all.reduce(0) { $0 + $1.gpu })
        let next = MacHealth.judge(
            .init(
                system: system, cpuBusy: cpu.verdict, gpuBusy: gpu.verdict,
                topCPU: top(.cpu, of: mean(recent.map(\.cpu)) * cores),
                topGPU: top(.gpu, of: gpuWhole),
                topMemory: top(
                    .memory, of: Double(system.map(DashboardCards.usedMemory) ?? 0)),
                memoryWarningHeld: pressure.isActive, limits: limits))
        if next != health { health = next }
    }
}

/// "Running normally", or what is wrong and which app is behind it.
struct DashboardHealthLine: View {
    @ObservedObject var now: DashboardNow
    let openProcess: (ProcessIdentity) -> Void
    let openArea: (AskArea) -> Void

    var body: some View {
        let health = now.health
        HStack(spacing: 10) {
            Image(systemName: Self.symbol(health.status))
                .font(.title3)
                .foregroundStyle(Self.color(health.status))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(health.headline).font(.callout.weight(.semibold))
                if let detail = health.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let finding = health.findings.first {
                if let cause = finding.cause {
                    Button(cause.isAppGroup ? "Show App" : "Show Process") { openProcess(cause) }
                }
                Button(finding.area == .storage ? "Show Disk Usage" : "Show in Explorer") {
                    openArea(finding.area)
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Self.color(health.status).opacity(health.status > .busy ? 0.14 : 0.08))
        )
        .accessibilityIdentifier("dashboard.health")
    }

    /// A different shape for each state, not only a different colour.
    static func symbol(_ status: AskStatus) -> String {
        switch status {
        case .unknown: return "hourglass"
        case .calm: return "checkmark.circle.fill"
        case .busy: return "gauge.with.dots.needle.67percent"
        case .unusual: return "exclamationmark.circle.fill"
        case .attention: return "exclamationmark.triangle.fill"
        }
    }

    static func color(_ status: AskStatus) -> Color {
        switch status {
        case .unknown: return .secondary
        case .calm: return .green
        case .busy: return .blue
        case .unusual: return .orange
        case .attention: return .red
        }
    }
}

/// What is using the Mac: now by app, or over the page's range by process.
struct DashboardAppsList: View {
    let now: DashboardNow
    let range: HistoryWindow
    /// The recorded ranking for the page's range, when it has loaded.
    let recorded: [ProcessConsumer]?
    @Binding var metric: AppUseMetric
    @Binding var showsRange: Bool
    let open: (ProcessIdentity) -> Void

    /// GPU use by app is not recorded, so it is always "Now" whatever was picked.
    private var overRange: Bool { showsRange && metric.recorded != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Metric", selection: $metric) {
                ForEach(AppUseMetric.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            DashboardAppRows(
                now: now, metric: metric, overRange: overRange, recorded: recorded, open: open)
            HStack {
                Picker(
                    "Period",
                    selection: Binding(get: { overRange }, set: { showsRange = $0 })
                ) {
                    Text("Now").tag(false)
                    Text(range.label).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).fixedSize()
                .disabled(metric.recorded == nil)
                .help(
                    metric.recorded == nil
                        ? "GPU use by app is only available now." : "Now, or the page's range.")
                Spacer(minLength: 0)
            }
        }
    }
}
