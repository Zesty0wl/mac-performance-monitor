import AppKit
import Combine
import MacPerfMonitorCore
import SwiftUI

/// The GPU tab: what the GPU is doing, who is using it, and how that has
/// changed over the selected range.
///
/// Laid out so the first screenful answers the common question without
/// scrolling: the headline cards across the top, then "who is using the GPU"
/// with the category split and AI workloads beside it, then ONE history panel
/// whose picker switches between utilization, power, bandwidth, Neural Engine
/// and temperature (it used to be six full-width chart panels stacked above
/// the process table), with the device read-outs and clock states beside it.
/// Explanations sit behind info buttons instead of under every panel.
///
/// Built like the Dashboard: the page is static SwiftUI chrome, every figure
/// that moves is an AppKit surface fed by `GPUTimelineStore` on each tick
/// (strip charts, card values and sparklines, read-outs, the state bars and
/// the category bar), and the "who is using the GPU" table is the process
/// table with GPU columns, its rows on screen refreshed at the dial rate and
/// re-ranked every 5 s. Device figures come from the IORegistry and IOReport
/// (see `docs/gpu-tab-design.md`); per-process GPU time from the AGX driver's
/// per-context accounting, no helper required.
struct GPUView: View {
    @Environment(\.samplerModel) private var model
    @EnvironmentObject private var appState: AppState
    @StateObject private var timeline = GPUTimelineStore()
    @StoredHistoryWindow("historyRange.gpu") private var range
    @State private var loadedRange: HistoryWindow?
    @State private var rows: [ProcessNode] = []
    @State private var rowsRevision = 0
    @State private var idleContexts = 0
    @State private var showIdle = false
    @State private var selection: Set<ProcessIdentity> = []
    @State private var sortOrder = [
        KeyPathComparator(\ProcessNode.process.gpuPercentValue, order: .reverse)
    ]
    @State private var aiWorkloads: [AIWorkloadRow] = []
    /// Point-based backing for the temperature chart. Unlike the columnar
    /// feeds above, temperatures need gap-correct optionals (rows recorded
    /// before the thermal columns existed must gap, not draw a 0 line), so
    /// this panel takes the same points path as the Disk and Energy tabs.
    /// Appended on the thermal cadence, not the dial rate, so the SwiftUI
    /// chart re-renders about every 5 s and stays out of the live budget.
    @State private var thermalPoints: [SystemHistoryPoint] = []

    /// AI workloads listed in the rail before the rest fold into "N more",
    /// so the panel stays level with the process table beside it.
    static let aiRowLimit = 4

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                pageHeader
                headlineCards
                GPUPanelRow {
                    processesPanel
                } side: {
                    categoriesPanel
                        .fixedSize(horizontal: false, vertical: true)
                    aiPanel
                }
                GPUPanelRow {
                    GPUHistoryPanel(timeline: timeline, thermalPoints: thermalPoints, range: range)
                } side: {
                    GPUDevicePanel(timeline: timeline)
                }
            }
            .padding(20)
        }
        .onAppear {
            model?.addGPUConsumer()
            model?.addProcessConsumer()
            model?.requestImmediateTick()
            reload()
            rebuildRows()
        }
        .onDisappear {
            model?.removeGPUConsumer()
            model?.removeProcessConsumer()
        }
        .onChange(of: range) { reload() }
        .onChange(of: appState.mainWindowVisible) { _, visible in if visible { reload() } }
        .onReceive(liveTicks) { _ in
            guard appState.mainWindowVisible, let model else { return }
            timeline.append(model.liveSystem, gpu: model.latestGPU)
            appendThermalPoint(model)
        }
        .onReceive(tableTicks) { _ in
            if appState.mainWindowVisible { rebuildRows() }
        }
        .onChange(of: sortOrder) { _, _ in rebuildRows() }
        .onChange(of: showIdle) { _, _ in rebuildRows() }
    }

    private var liveTicks: AnyPublisher<Void, Never> {
        model?.liveTick.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
    }

    private var tableTicks: AnyPublisher<Int, Never> {
        model?.$displayProcessesVersion.dropFirst().eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }

    // MARK: - Data

    private func reload() {
        guard let model else { return }
        let requested = range
        model.loadSystemHistory(requested) { points in
            guard range == requested else { return }
            timeline.replace(
                points, span: requested.seconds, live: model.liveSystem, gpu: model.latestGPU)
            thermalPoints = points
            loadedRange = requested
        }
    }

    /// Append the live thermal reading, but only when a fresh SMC sample has
    /// actually landed (the reader throttles to ~5 s), so the points-based
    /// chart below re-renders at the thermal cadence rather than the dial rate.
    private func appendThermalPoint(_ model: SamplerModel) {
        guard let live = model.liveSystem, live.cpuDieC != nil else { return }
        if let last = thermalPoints.last {
            guard live.timestamp.timeIntervalSince(last.date) >= 4 else { return }
        }
        var point = SystemHistoryPoint(
            date: live.timestamp, pressurePercent: live.pressurePercent,
            appMemory: live.appMemory, wired: live.wired, compressed: live.compressed,
            cachedFiles: live.cachedFiles, swapUsed: live.swapUsed)
        point.cpuDieC = live.cpuDieC
        point.gpuDieC = live.gpuDieC
        point.fanRPM = live.fanRPM
        thermalPoints.append(point)
        let cutoff = Date().addingTimeInterval(-range.seconds)
        if thermalPoints.first.map({ $0.date < cutoff }) ?? false {
            thermalPoints.removeAll { $0.date < cutoff }
        }
    }

    /// The table's rows: processes with a Metal context, ranked by the active
    /// sort. Contexts that are idle (no share and nothing submitted for a
    /// minute) are folded into a count unless "show idle" is on, so the table
    /// reads as "who is using the GPU" rather than "who has ever used it".
    private func rebuildRows() {
        guard let model else { return }
        let all = model.displayProcesses.filter { $0.gpuTimeNanos != nil }
        let shown = showIdle ? all : all.filter { Self.isRecentlyActive($0) }
        var nodes = ProcessListView.sortedNodes(shown, comparators: sortOrder)
        for index in nodes.indices {
            nodes[index].badge = model.gpuWorkload(for: nodes[index].id)?.category.label ?? ""
        }
        rows = nodes
        rowsRevision &+= 1
        idleContexts = all.count - shown.count
        timeline.publishShares(all, workloads: { model.gpuWorkload(for: $0) })
        aiWorkloads = all.compactMap { process -> AIWorkloadRow? in
            guard let info = model.gpuWorkload(for: process.id), info.category == .aiML else {
                return nil
            }
            return AIWorkloadRow(
                id: process.id, name: process.labeledName, runtime: info.runtime,
                model: info.model, gpuPercent: process.gpuPercentValue,
                footprint: process.physFootprint, lastActive: process.gpuLastActive,
                active: Self.isRecentlyActive(process))
        }
        .sorted { ($0.active ? 1 : 0, $0.gpuPercent) > ($1.active ? 1 : 0, $1.gpuPercent) }
    }

    private static func isRecentlyActive(_ process: ProcessSample) -> Bool {
        process.isGPUActive || process.gpuIdleSeconds < 60
    }

    // MARK: - Header

    private var pageHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            GPUPageTitle(timeline: timeline)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("HISTORY")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
                Picker("Range", selection: $range) {
                    ForEach(HistoryWindow.allCases) { r in Text(r.label).tag(r) }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    /// All six cards on one row whenever the window is wide enough (the
    /// row spans the page, not just the main column, which is what lets the
    /// default 1280 pt window fit them), wrapping to a 3 x 2 grid otherwise.
    private var headlineCards: some View {
        MetricCardsRow(cards: timeline.cardTemplates, xDomain: nil, loading: false)
    }

    // MARK: - Processes

    /// Table height for a row count: header plus 24 pt rows.
    private static func tableHeight(rows: Int) -> CGFloat { CGFloat(rows) * 24 + 30 }

    private var processesPanel: some View {
        GPUPanel(
            "Who is using the GPU", systemImage: "list.bullet.rectangle",
            info:
                "GPU is the share of one GPU the process used over the last few seconds (the figure Activity Monitor calls % GPU); GPU ms/s is the same as milliseconds of GPU time per second. Browsers, Electron apps and Safari do their GPU work in helper processes, which appear under their own names."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                ProcessOutlineTable(
                    rows: rows, revision: rowsRevision, layout: .processes, leakingIDs: [],
                    terminatedIDs: [], selection: $selection, sortOrder: $sortOrder,
                    menu: { _ in nil },
                    values: model?.processValuesTick.eraseToAnyPublisher()
                        ?? Empty().eraseToAnyPublisher(),
                    onVisibleRowsChange: { pids in model?.setVisibleProcesses(pids) },
                    columns: ProcessOutlineTable.ColumnSpec.gpu
                )
                // At least six rows, ideally every active process up to twelve,
                // and taller still when the rail beside it is: the row matches
                // the panels' heights, so the table takes up any slack.
                .frame(
                    minHeight: Self.tableHeight(rows: 6),
                    idealHeight: Self.tableHeight(rows: min(max(rows.count, 6), 12)),
                    maxHeight: .infinity)
                HStack {
                    Text(idleSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Show idle contexts", isOn: $showIdle)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                }
            }
        }
    }

    private var idleSummary: String {
        if idleContexts == 0 { return t("%@ processes with a Metal context.", String(rows.count)) }
        return t(
            "%1$@ using the GPU · %2$@ more hold an idle Metal context.",
            String(rows.count), String(idleContexts))
    }

    // MARK: - Rail

    private var categoriesPanel: some View {
        GPUPanel(
            "By category", systemImage: "chart.bar.fill",
            info:
                "Each process's GPU share, grouped by what it is: AI and ML runtimes, display and app UI, media, and everything else. Shares can overlap on the GPU, so the bar is the split of the busy time, not of the whole device."
        ) {
            GPUShareSurface(feed: timeline.shareFeed)
        }
    }

    private var aiPanel: some View {
        GPUPanel(
            "AI workloads", systemImage: "brain",
            info:
                "GPU runtimes are identified by name. ANE time is counted separately across resource groups. Shared inference services can perform work for several apps, so this is not per-app ANE attribution."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if aiWorkloads.isEmpty {
                    Text("No AI or ML runtime is using the GPU.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(aiWorkloads.prefix(Self.aiRowLimit)) { row in
                        AIWorkloadRowView(row: row)
                    }
                    if aiWorkloads.count > Self.aiRowLimit {
                        Text(t("%@ more", String(aiWorkloads.count - Self.aiRowLimit)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Divider()
                HStack(spacing: 6) {
                    Text("Neural Engine")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    LiveText(
                        feed: timeline.aneStatusText,
                        font: .systemFont(ofSize: 11, weight: .medium),
                        alignment: .right
                    )
                    .frame(width: 150, alignment: .trailing)
                }
            }
        }
    }
}

/// One row of the page: a flexible main panel and the fixed-width rail
/// beside it, sized to the taller of the two so the panels line up. The
/// panels fill the row's height (`GPUPanel` stretches), and the row reports
/// its natural height rather than taking all the space the scroll view offers.
private struct GPUPanelRow<Main: View, Side: View>: View {
    @ViewBuilder var main: () -> Main
    @ViewBuilder var side: () -> Side

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            main()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            VStack(alignment: .leading, spacing: 16) {
                side()
            }
            .frame(width: MainRailLayout<EmptyView, EmptyView>.railWidth)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - History panel

/// The charts the history panel switches between. The two Neural Engine
/// charts share a page side by side.
enum GPUHistoryChart: String, CaseIterable, Identifiable {
    case utilization, power, clock, bandwidth, neuralEngine, temperature

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .utilization: return "Utilization"
        case .power: return "Power"
        case .clock: return "Clock"
        case .bandwidth: return "Bandwidth"
        case .neuralEngine: return "Neural Engine"
        case .temperature: return "Temperature"
        }
    }
}

/// One panel for every GPU timeline, switched by a picker in its header.
/// Only the selected chart is mounted; the store keeps publishing every feed,
/// so switching shows the current window straight away.
struct GPUHistoryPanel: View {
    /// Shared by every chart page so switching never changes the panel height
    /// by more than the page's read-outs. Every page's charts grow past it to
    /// fill the row when the Device panel beside them is taller.
    static let chartHeight: CGFloat = 170

    /// The panel's horizontal padding plus the header's minimum spacer, added
    /// to the measured header to decide whether the picker fits beside the
    /// title.
    static let headerChrome: CGFloat = 32 + 8

    @ObservedObject var timeline: GPUTimelineStore
    let thermalPoints: [SystemHistoryPoint]
    let range: HistoryWindow
    @AppStorage("gpu.historyChart") private var chart: GPUHistoryChart = .utilization
    /// The panel's width from the layout pass, the same approach as
    /// `MetricCardsRow` (a `ViewThatFits` would measure the charts twice).
    @State private var width: CGFloat = 0
    /// The natural width of the title row with the picker in it, measured from
    /// a hidden copy. It was a fixed 640 pt, which fitted five English
    /// segments; with six (the Clock page) the header needs about 712 pt, more
    /// in German and Russian, and a panel between the two overflowed its row.
    @State private var headerWidth: CGFloat = 0

    private var pickerInHeader: Bool {
        width == 0 || headerWidth == 0 || width >= headerWidth + Self.headerChrome
    }

    var body: some View {
        GPUPanel("Over time", systemImage: "chart.xyaxis.line", info: info) {
            if pickerInHeader { picker }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if !pickerInHeader { picker }
                page
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
        }
        // A background never affects the panel's size, so measuring here
        // cannot feed back into the width it is compared with.
        .background(alignment: .topLeading) {
            HStack(spacing: 7) {
                Image(systemName: "chart.xyaxis.line").font(.subheadline)
                Text("Over time").font(.headline).lineLimit(1)
                Image(systemName: "info.circle")
                picker
            }
            .fixedSize()
            .hidden()
            .accessibilityHidden(true)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                headerWidth = $0
            }
        }
    }

    private var picker: some View {
        Picker("Chart", selection: $chart) {
            ForEach(GPUHistoryChart.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .labelsHidden()
        .fixedSize()
    }

    private var info: LocalizedStringKey? {
        switch chart {
        case .utilization:
            return
                "Device utilization shows how much the GPU was busy. Renderer and tiler are parts of its graphics pipeline. GPU awake shows time powered and clocked, including time waiting for work."
        case .power:
            return
                "Reported chip power, averaged over the sampling interval. ANE activity is measured separately from kernel time accounting, not inferred from power."
        case .clock:
            return
                "The GPU's mean clock while awake, against the chip's top clock. A GPU that stays busy but drops below its usual clock is being held back by heat or power; the Device panel's Limits page shows which."
        case .temperature:
            return
                "Each line is the hottest sensor of its domain: CPU die in orange, GPU die in red. High numbers under load are normal; the Energy tab keeps the long-term thermal record and the throttling log."
        // These pages carry their own notes under the chart.
        case .bandwidth, .neuralEngine:
            return nil
        }
    }

    @ViewBuilder private var page: some View {
        switch chart {
        case .utilization:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 22) {
                    GPULiveStat(label: "DEVICE", feed: timeline.utilizationText)
                    GPULiveStat(label: "RENDERER", feed: timeline.rendererText)
                    GPULiveStat(label: "TILER", feed: timeline.tilerText)
                    GPULiveStat(label: "GPU awake", feed: timeline.activeText)
                    Spacer()
                }
                LiveTrendChart(feed: timeline.utilizationFeed, scrubbable: true)
                    .frame(
                        minHeight: Self.chartHeight, idealHeight: Self.chartHeight,
                        maxHeight: .infinity)
            }
        case .power:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 22) {
                    GPULiveStat(
                        label: "GPU", feed: timeline.gpuWattsText, tint: NSColor(DiskStyle.read))
                    GPULiveStat(
                        label: "CPU", feed: timeline.cpuWattsText, tint: .secondaryLabelColor)
                    Spacer()
                }
                LiveTrendChart(feed: timeline.powerFeed, scrubbable: true)
                    .frame(
                        minHeight: Self.chartHeight, idealHeight: Self.chartHeight,
                        maxHeight: .infinity)
            }
        case .clock:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 22) {
                    GPULiveStat(label: "CLOCK", feed: timeline.clockText, tint: .systemOrange)
                    GPULiveStat(label: "LIMITED", feed: timeline.device.limitedText)
                    GPULiveStat(label: "GPU awake", feed: timeline.activeText)
                    Spacer()
                }
                LiveTrendChart(feed: timeline.clockFeed, scrubbable: true)
                    .frame(
                        minHeight: Self.chartHeight, idealHeight: Self.chartHeight,
                        maxHeight: .infinity)
                TrendStatisticsCaption(model: timeline.clockFeed.model)
            }
        case .bandwidth:
            GPUBandwidthPanel(timeline: timeline)
        case .neuralEngine:
            // Read-outs, charts and notes each share a row, so the two charts
            // stretch together and stay level however long either note is.
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 20) {
                    ANEReadout(
                        label: "ANE time", value: timeline.aneTimeText,
                        status: timeline.aneStatusText)
                    ANEReadout(
                        label: "ANE power", value: timeline.anePowerText,
                        status: timeline.anePowerStatusText)
                }
                HStack(spacing: 20) {
                    LiveTrendChart(feed: timeline.aneFeed, scrubbable: true)
                    LiveTrendChart(feed: timeline.anePowerFeed, scrubbable: true)
                }
                .frame(
                    minHeight: Self.chartHeight, idealHeight: Self.chartHeight,
                    maxHeight: .infinity)
                HStack(alignment: .top, spacing: 20) {
                    TrendStatisticsCaption(model: timeline.aneFeed.model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    TrendStatisticsCaption(model: timeline.anePowerFeed.model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .temperature:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 22) {
                    GPULiveStat(
                        label: "GPU DIE", feed: timeline.temperatureText,
                        tint: NSColor(ThermalStyle.gpu))
                    GPULiveStat(label: "FAN", feed: timeline.fanText)
                    Spacer()
                }
                TemperatureChart(
                    points: thermalPoints,
                    xDomain: LiveChartGeometry.trailingDomain(
                        latest: thermalPoints.last?.date, span: range.seconds),
                    showsTimeAxis: true
                )
                .frame(
                    minHeight: Self.chartHeight, idealHeight: Self.chartHeight, maxHeight: .infinity
                )
            }
        }
    }
}

/// A small uppercase label over a live value, for the read-outs above each
/// history chart.
private struct GPULiveStat: View {
    let label: LocalizedStringKey
    let feed: TextFeed
    var tint: NSColor = .labelColor

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            LiveText(feed: feed, color: tint)
                .frame(width: 96)
        }
    }
}

/// The page title: chip name and core count, re-rendered only when the
/// device is first read.
private struct GPUPageTitle: View {
    @ObservedObject var timeline: GPUTimelineStore

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(timeline.chipName ?? "GPU")
                .font(.headline)
            Text(timeline.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// One detected AI workload.
struct AIWorkloadRow: Identifiable, Equatable {
    var id: ProcessIdentity
    var name: String
    var runtime: String?
    var model: String?
    var gpuPercent: Double
    var footprint: UInt64
    var lastActive: Date?
    var active: Bool
}

private struct AIWorkloadRowView: View {
    let row: AIWorkloadRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(row.active ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "%.0f%%", row.gpuPercent))
                    .font(.callout.monospacedDigit().weight(.semibold))
                Text(ByteFormat.string(row.footprint))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let runtime = row.runtime { parts.append(runtime) }
        if let model = row.model { parts.append(model) }
        if !row.active { parts.append(t("idle")) }
        return parts.isEmpty ? "GPU" : parts.joined(separator: " · ")
    }
}

// MARK: - Panel chrome

/// A titled panel. `info` puts the panel's explanation behind an info button
/// in the header rather than as a caption under the content, and `accessory`
/// sits at the header's trailing edge (the history panel's chart picker). The
/// panel fills the height it is offered, so panels in a `GPUPanelRow` match.
struct GPUPanel<Accessory: View, Content: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    let info: LocalizedStringKey?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    @State private var showsInfo = false

    init(
        _ title: LocalizedStringKey, systemImage: String, info: LocalizedStringKey? = nil,
        @ViewBuilder accessory: @escaping () -> Accessory,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.info = info
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                if let info {
                    Button {
                        showsInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("More info")
                    .accessibilityLabel("More info")
                    .popover(isPresented: $showsInfo) {
                        Text(info)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(16)
                            .frame(width: 340)
                    }
                }
                Spacer(minLength: 8)
                accessory()
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.quaternary.opacity(0.35))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

extension GPUPanel where Accessory == EmptyView {
    init(
        _ title: LocalizedStringKey, systemImage: String, info: LocalizedStringKey? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            title, systemImage: systemImage, info: info, accessory: { EmptyView() },
            content: content)
    }
}

enum ANEActivityPresentation {
    static func value(_ gpu: GPUSample?) -> String? {
        guard let rate = gpu?.aneTimeMillisecondsPerSecond, rate.isFinite, rate >= 0 else {
            return nil
        }
        let value = MetricUnit.millisecondsPerSecond.format(rate)
        return gpu?.aneSampleIsPartial == false ? value : t("At least %@", value)
    }

    static func status(_ gpu: GPUSample?) -> String {
        guard let rate = gpu?.aneTimeMillisecondsPerSecond, rate.isFinite, rate >= 0 else {
            return t("Unavailable")
        }
        if gpu?.aneSampleIsPartial != false { return t("Partial coverage") }
        return rate > 0 ? t("Active") : t("No activity recorded")
    }
}

/// The Neural Engine time chart, one half of the history panel's Neural
/// Engine page (beside `ANEPowerPanel`).
struct ANEActivityPanel: View {
    @ObservedObject var timeline: GPUTimelineStore

    var body: some View {
        ANEChartSection(
            label: "ANE time", value: timeline.aneTimeText, status: timeline.aneStatusText,
            feed: timeline.aneFeed)
    }
}

enum ANEPowerPresentation {
    static func value(_ gpu: GPUSample?) -> String? {
        if gpu?.anePowerRequiresHelper == true { return t("Helper required") }
        return gpu?.reportedANEPowerWatts.map(MetricUnit.watts.format)
    }

    static func status(_ gpu: GPUSample?) -> String {
        if gpu?.anePowerRequiresHelper == true { return t("Enable elevated coverage") }
        return gpu?.reportedANEPowerWatts == nil ? t("Unavailable") : t("powermetrics (root)")
    }
}

/// The Neural Engine power chart, the other half of the Neural Engine page.
struct ANEPowerPanel: View {
    @ObservedObject var timeline: GPUTimelineStore

    var body: some View {
        ANEChartSection(
            label: "ANE power", value: timeline.anePowerText, status: timeline.anePowerStatusText,
            feed: timeline.anePowerFeed)
    }
}

/// A labelled value and status over a chart and its statistics legend.
private struct ANEChartSection: View {
    let label: LocalizedStringKey
    let value: TextFeed
    let status: TextFeed
    let feed: TrendFeed

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ANEReadout(label: label, value: value, status: status)
            LiveTrendChart(feed: feed, scrubbable: true)
                .frame(
                    minHeight: GPUHistoryPanel.chartHeight,
                    idealHeight: GPUHistoryPanel.chartHeight,
                    maxHeight: .infinity)
            TrendStatisticsCaption(model: feed.model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An ANE figure's label and live value, with its status at the trailing edge.
private struct ANEReadout: View {
    let label: LocalizedStringKey
    let value: TextFeed
    let status: TextFeed

    var body: some View {
        HStack(alignment: .lastTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .textCase(.uppercase)
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                LiveText(feed: value)
                    .frame(minWidth: 90, maxWidth: 160, alignment: .leading)
            }
            Spacer(minLength: 8)
            // Shrinks so the pair still sits side by side in the narrowest
            // window; the status is a short phrase.
            LiveText(feed: status, font: .systemFont(ofSize: 11), alignment: .right)
                .frame(minWidth: 70, maxWidth: 160, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Store

/// Owns the GPU page's window of system samples and every feed its surfaces
/// repaint from. Its only published values are the chip identity (set once),
/// so the page body re-evaluates a handful of times per session, never per
/// tick.
@MainActor
final class GPUTimelineStore: ObservableObject {
    @Published private(set) var chipName: String?
    @Published private(set) var subtitle = "Apple silicon GPU"

    private var window = SystemHistoryWindow(span: 3600)
    private var powerTop: Double = 5
    private var aneTop: Double = 1000
    private var anePowerTop: Double = 1
    private var memoryTop: Double = 1
    private var bandwidthTop: Double = 1
    @Published private(set) var aneStatisticsInterval: TimeInterval = 30
    /// Follows the recording interval, not the stored row's duration: rows
    /// written every 10 seconds each cover one, and a late row is not a gap.
    private var gapThreshold: TimeInterval = 15
    private var didDescribeDevice = false

    let utilizationFeed = TrendFeed()
    let powerFeed = TrendFeed()
    let aneFeed = TrendFeed()
    let anePowerFeed = TrendFeed()
    let bandwidthChartFeed = TrendFeed()
    let cardFeeds: [MetricCardFeed] = (0..<6).map { _ in MetricCardFeed() }
    private(set) var cardTemplates: [MetricCardData] = []

    let utilizationText = TextFeed()
    let rendererText = TextFeed()
    let tilerText = TextFeed()
    let activeText = TextFeed()
    let gpuWattsText = TextFeed()
    let aneTimeText = TextFeed()
    let anePowerText = TextFeed()
    let anePowerStatusText = TextFeed()
    let cpuWattsText = TextFeed()
    let chipText = TextFeed()
    let coresText = TextFeed()
    let memoryText = TextFeed()
    let allocatedText = TextFeed()
    let temperatureText = TextFeed()
    let fanText = TextFeed()
    let throttleText = TextFeed()
    let capText = TextFeed()
    let recoveryText = TextFeed()
    let aneStatusText = TextFeed()
    let statesFeed = GPUStatesFeed()
    let bandwidthFeed = GPUBandwidthFeed()
    let shareFeed = GPUShareFeed()
    let clockFeed = TrendFeed()
    let clockText = TextFeed()
    let device = GPUDeviceFeeds()
    private var clockTop: Double = 500

    init() {
        cardTemplates = Self.makeCardTemplates(feeds: cardFeeds)
    }

    func replace(
        _ points: [SystemHistoryPoint], span: TimeInterval, live: SystemSample?, gpu: GPUSample?
    ) {
        window.replace(points, span: span)
        if let live { window.append(Self.point(from: live)) }
        let sourceSpacing = window.values(.bucketDuration).filter(\.isFinite).max() ?? 0
        aneStatisticsInterval = ChartStatistics.interval(span: span, minimum: sourceSpacing)
        gapThreshold = ChartGap.threshold(
            expectedSpacing: max(sourceSpacing, SamplerModel.configuredHighResInterval()))
        aneTop = 1000
        anePowerTop = 1
        memoryTop = 1
        bandwidthTop = 1
        refreshPowerTop()
        publish(gpu, replacingHistory: true)
    }

    func append(_ system: SystemSample?, gpu: GPUSample?) {
        if let system, window.append(Self.point(from: system)) {
            refreshPowerTop()
        }
        publish(gpu)
    }

    /// Group the processes' GPU shares by workload category for the bar.
    func publishShares(
        _ processes: [ProcessSample], workloads: (ProcessIdentity) -> GPUWorkloadInfo?
    ) {
        var totals: [GPUWorkloadCategory: Double] = [:]
        var counts: [GPUWorkloadCategory: Int] = [:]
        for process in processes where process.isGPUActive {
            let category = workloads(process.id)?.category ?? .other
            totals[category, default: 0] += process.gpuPercentValue
            counts[category, default: 0] += 1
        }
        let slices = GPUWorkloadCategory.allCases.map { category in
            GPUShareSlice(
                name: category.label, percent: totals[category] ?? 0,
                count: counts[category] ?? 0, color: Self.color(for: category))
        }
        shareFeed.publish(slices)
    }

    private func refreshPowerTop() {
        let peak = window.peak(.gpuPowerWatts) ?? 0
        powerTop = LiveChartGeometry.niceCeiling(max(peak * 1.15, 1))
        let anePeak = window.values(.aneTimePeak).filter(\.isFinite).max() ?? 0
        aneTop = max(aneTop, LiveChartGeometry.niceCeiling(max(anePeak * 1.1, 1000)))
        let powerPeak = window.values(.anePowerPeak).reduce(0.0) { $1.isFinite ? max($0, $1) : $0 }
        anePowerTop = max(anePowerTop, LiveChartGeometry.niceCeiling(max(powerPeak * 1.15, 1)))
        let clockPeak = window.values(.gpuClockPeak).reduce(0.0) { $1.isFinite ? max($0, $1) : $0 }
        clockTop = max(clockTop, LiveChartGeometry.niceCeiling(max(clockPeak, 500)))
        let memoryPeak = window.values(.gpuMemoryPeak).reduce(0.0) {
            $1.isFinite ? max($0, $1) : $0
        }
        memoryTop = max(memoryTop, LiveChartGeometry.niceCeiling(max(memoryPeak * 1.12, 1)))
        for direction in GPUBandwidthDirection.allCases {
            let peak = window.values(direction.columns.peak).reduce(0.0) {
                $1.isFinite ? max($0, $1) : $0
            }
            bandwidthTop = max(bandwidthTop, LiveChartGeometry.niceCeiling(max(peak * 1.12, 1)))
        }
    }

    private func publish(_ gpu: GPUSample?, replacingHistory: Bool = false) {
        let domain = window.xDomain
        let level = CPULevel(fraction: (gpu?.utilization ?? 0) / 100)

        // Timelines.
        var utilization = TrendModel()
        utilization.series = [
            TrendSurfaceSeries(
                column: LiveColumn(window, .gpuUtilization), color: level.color, filled: true)
        ]
        utilization.xDomain = domain
        utilization.yDomain = 0...100
        utilization.yTicks = [0, 25, 50, 75, 100]
        utilization.showsTimeAxis = true
        utilization.accessibilityLabel = t("GPU utilization timeline")
        utilization.accessibilityValue =
            gpu.map { t("Currently %@ percent.", String(Int($0.utilization.rounded()))) }
            ?? t("No data yet.")
        utilizationFeed.publish(utilization)

        var bandwidth = TrendModel()
        bandwidth.series = GPUBandwidthDirection.allCases.map { direction in
            let columns = direction.columns
            var column = LiveColumn(
                window, columns.value, peak: columns.peak, minimum: columns.minimum)
            column.weights = window.values(columns.count)
            return TrendSurfaceSeries(column: column, color: direction.color, name: direction.title)
        }
        bandwidth.xDomain = domain
        bandwidth.yDomain = 0...bandwidthTop
        bandwidth.yFormat = {
            t("%@ GB/s", $0.formatted(.number.precision(.fractionLength(0...1))))
        }
        bandwidth.detailFormat = {
            t("~%@ GB/s", $0.formatted(.number.precision(.fractionLength(0...1))))
        }
        bandwidth.valueUnit = "GB/s"
        bandwidth.showsTimeAxis = true
        bandwidth.leftGutter = 72
        bandwidth.plotBorder = true
        bandwidth.statisticsInterval = aneStatisticsInterval
        bandwidth.gapThreshold = gapThreshold
        bandwidth.statisticsNote = t(
            "Approximate GPU memory bandwidth based on buckets reported by macOS. Actual bandwidth may be higher. Missing readings and older logs are gaps."
        )
        bandwidth.accessibilityLabel = t("GPU bandwidth history")
        bandwidth.accessibilityValue = bandwidth.statisticsNote ?? ""
        bandwidthChartFeed.publish(bandwidth, replacingHistory: replacingHistory)

        var power = TrendModel()
        power.series = [
            TrendSurfaceSeries(
                column: LiveColumn(window, .gpuPowerWatts), color: DiskStyle.read, filled: true)
        ]
        power.xDomain = domain
        power.yDomain = 0...powerTop
        power.yFormat = { String(format: "%.1f W", $0) }
        power.showsTimeAxis = true
        power.leftGutter = 48
        power.accessibilityLabel = t("GPU power timeline")
        power.accessibilityValue =
            gpu?.gpuPowerWatts.map { t("GPU %@ watts.", String(format: "%.2f", $0)) }
            ?? t("No data yet.")
        powerFeed.publish(power)

        var aneColumn = LiveColumn(
            window, .aneTimeMillisecondsPerSecond, peak: .aneTimePeak, minimum: .aneTimeMinimum)
        aneColumn.weights = window.values(.aneTimeSampleCount)
        var ane = TrendModel()
        ane.series = [TrendSurfaceSeries(column: aneColumn, color: .purple, name: t("ANE time"))]
        ane.xDomain = domain
        ane.yDomain = 0...aneTop
        ane.yFormat = MetricUnit.millisecondsPerSecond.format
        ane.detailFormat = MetricUnit.millisecondsPerSecond.format
        ane.valueUnit = "ms/s"
        ane.showsTimeAxis = true
        ane.leftGutter = 78
        ane.plotBorder = true
        ane.statisticsInterval = aneStatisticsInterval
        ane.gapThreshold = gapThreshold
        ane.statisticsNote = t(
            "Accounted ANE time per second, not percent of compute capacity. Partial readings are lower bounds. Missing readings are gaps."
        )
        ane.accessibilityLabel = t("Neural Engine activity timeline")
        ane.accessibilityValue = ANEActivityPresentation.value(gpu) ?? t("Unavailable")
        aneFeed.publish(ane)

        var anePowerColumn = LiveColumn(
            window, .anePowerWatts, peak: .anePowerPeak, minimum: .anePowerMinimum)
        anePowerColumn.weights = window.values(.anePowerSampleCount)
        var anePower = TrendModel()
        anePower.series = [
            TrendSurfaceSeries(column: anePowerColumn, color: .pink, name: t("ANE power"))
        ]
        anePower.xDomain = domain
        anePower.yDomain = 0...anePowerTop
        anePower.yFormat = MetricUnit.watts.format
        anePower.detailFormat = MetricUnit.watts.format
        anePower.valueUnit = "W"
        anePower.showsTimeAxis = true
        anePower.leftGutter = 62
        anePower.plotBorder = true
        anePower.statisticsInterval = aneStatisticsInterval
        anePower.gapThreshold = gapThreshold
        anePower.statisticsNote = t(
            "Reported ANE power from powermetrics through the privileged helper. This is an estimate, not utilization. Gaps mean no fresh power reading."
        )
        anePower.accessibilityLabel = t("Neural Engine power timeline")
        anePower.accessibilityValue = ANEPowerPresentation.value(gpu) ?? t("Unavailable")
        anePowerFeed.publish(anePower)

        // Cards.
        let watts: (Double?) -> String? = { $0.map { String(format: "%.2f W", $0) } }
        cardFeeds[0].publish(
            value: gpu.map { "\(Int($0.utilization.rounded()))%" }, tint: NSColor(level.color),
            column: LiveColumn(window, .gpuUtilization), xDomain: domain, yDomain: 0...100)
        cardFeeds[1].publish(
            value: watts(gpu?.gpuPowerWatts), tint: NSColor(DiskStyle.read),
            column: LiveColumn(window, .gpuPowerWatts), xDomain: domain, yDomain: 0...powerTop)
        cardFeeds[2].publish(
            value: ANEActivityPresentation.value(gpu), tint: NSColor(.purple), column: aneColumn,
            xDomain: domain, yDomain: 0...aneTop,
            peak: t("Axis max %@", MetricUnit.millisecondsPerSecond.format(aneTop)),
            statisticsInterval: aneStatisticsInterval, gapThreshold: gapThreshold,
            name: t("ANE time"), format: MetricUnit.millisecondsPerSecond.format,
            statisticsNote: ane.statisticsNote)
        var memoryColumn = LiveColumn(
            window, .gpuMemoryBytes, peak: .gpuMemoryPeak, minimum: .gpuMemoryMinimum)
        memoryColumn.weights = window.values(.gpuMemorySampleCount)
        cardFeeds[3].publish(
            value: gpu?.inUseMemoryBytes.map { ByteFormat.string($0) }, tint: NSColor(.teal),
            column: memoryColumn, xDomain: domain, yDomain: 0...memoryTop,
            statisticsInterval: aneStatisticsInterval, gapThreshold: gapThreshold,
            name: t("GPU memory"), format: MetricUnit.bytes.format,
            statisticsNote: t(
                "GPU clients use the same RAM as the CPU. This is not a separate bank of video memory. Older logs have no GPU memory data."
            ))
        var activeColumn = LiveColumn(
            window, .gpuActiveResidency, peak: .gpuActivePeak, minimum: .gpuActiveMinimum)
        activeColumn.weights = window.values(.gpuActiveSampleCount)
        cardFeeds[4].publish(
            value: gpu?.activeResidency.map(MetricUnit.percent.format), tint: NSColor(.orange),
            column: activeColumn, xDomain: domain, yDomain: 0...100,
            statisticsInterval: aneStatisticsInterval, gapThreshold: gapThreshold,
            name: t("GPU awake"), format: MetricUnit.percent.format,
            statisticsNote: t(
                "Powered and clocked time, not GPU workload. Missing readings are gaps."))
        cardFeeds[5].publish(
            value: ANEPowerPresentation.value(gpu), tint: .systemPink, column: anePowerColumn,
            xDomain: domain, yDomain: 0...anePowerTop,
            peak: t("Axis max %@", MetricUnit.watts.format(anePowerTop)),
            statisticsInterval: aneStatisticsInterval, gapThreshold: gapThreshold,
            name: t("ANE power"), format: MetricUnit.watts.format,
            statisticsNote: anePower.statisticsNote)

        // Read-outs.
        utilizationText.publish(gpu.map { "\(Int($0.utilization.rounded()))%" } ?? "--")
        rendererText.publish(gpu?.renderUtilization.map { "\(Int($0.rounded()))%" } ?? "--")
        tilerText.publish(gpu?.tilerUtilization.map { "\(Int($0.rounded()))%" } ?? "--")
        activeText.publish(gpu?.activeResidency.map { "\(Int($0.rounded()))%" } ?? "--")
        gpuWattsText.publish(watts(gpu?.gpuPowerWatts) ?? "--")
        aneTimeText.publish(ANEActivityPresentation.value(gpu) ?? t("Unavailable"))
        anePowerText.publish(ANEPowerPresentation.value(gpu) ?? t("Unavailable"))
        anePowerStatusText.publish(ANEPowerPresentation.status(gpu))
        cpuWattsText.publish(watts(gpu?.cpuPowerWatts) ?? "--")
        memoryText.publish(gpu?.inUseMemoryBytes.map { ByteFormat.string($0) } ?? "--")
        allocatedText.publish(gpu?.allocatedMemoryBytes.map { ByteFormat.string($0) } ?? "--")
        temperatureText.publish(
            gpu?.dieTemperatureC.map { TemperatureFormat.string($0) } ?? "--")
        // Read-out *values* need translating as much as the labels beside them.
        // "Thermal limit active" and "Power cap none" are disambiguating keys: a
        // bare "Active"/"None" already label other things, and en.lproj renders
        // these back to the short English words.
        fanText.publish(gpu?.fanRPM.map { $0 == 0 ? t("Off") : t("%@ rpm", String($0)) } ?? "--")
        if let throttled = gpu?.throttled {
            throttleText.publish(
                throttled ? t("Thermal limit active") : t("Thermal limit none"),
                color: throttled ? .systemOrange : nil)
        } else {
            throttleText.publish("--")
        }
        capText.publish(
            gpu?.powerCapPercent.map {
                $0 >= 99.5 ? t("Power cap none") : t("%@%% of max", String(Int($0.rounded())))
            } ?? "--")
        recoveryText.publish(gpu?.recoveryCount.map { "\($0)" } ?? "--")
        aneStatusText.publish(ANEActivityPresentation.status(gpu))
        statesFeed.publish(gpu?.performanceStates ?? [], active: gpu?.activeResidency)
        device.publish(gpu)
        clockText.publish(gpu?.clockMHz.map(GPUDevicePresentation.megahertz) ?? "--")
        if let maximum = gpu?.maximumClockMHz, maximum > 0, maximum > clockTop {
            // A fixed scale at the chip's top clock, so a throttled GPU reads
            // as a lower line rather than a rescaled one.
            clockTop = LiveChartGeometry.niceCeiling(maximum)
        }
        var clockColumn = LiveColumn(
            window, .gpuClockMHz, peak: .gpuClockPeak, minimum: .gpuClockMinimum)
        clockColumn.weights = window.values(.gpuClockSampleCount)
        var clock = TrendModel()
        clock.series = [
            TrendSurfaceSeries(column: clockColumn, color: .orange, name: t("GPU clock"))
        ]
        clock.xDomain = domain
        clock.yDomain = 0...clockTop
        clock.yFormat = GPUDevicePresentation.megahertz
        clock.detailFormat = GPUDevicePresentation.megahertz
        clock.valueUnit = "MHz"
        clock.showsTimeAxis = true
        clock.leftGutter = 72
        clock.plotBorder = true
        clock.statisticsInterval = aneStatisticsInterval
        clock.gapThreshold = gapThreshold
        clock.statisticsNote = t(
            "Mean clock while the GPU was awake. Time powered off is a gap, not zero. Older logs have no clock data."
        )
        clock.accessibilityLabel = t("GPU clock history")
        clock.accessibilityValue =
            gpu?.clockMHz.map(GPUDevicePresentation.megahertz) ?? t("Unavailable")
        clockFeed.publish(clock, replacingHistory: replacingHistory)
        bandwidthFeed.publish(gpu?.bandwidth)

        if !didDescribeDevice, let gpu {
            didDescribeDevice = true
            chipName = gpu.name ?? t("Apple silicon GPU")
            var parts: [String] = []
            if let cores = gpu.coreCount { parts.append(t("%@-core GPU", String(cores))) }
            parts.append(t("unified memory"))
            subtitle = parts.joined(separator: " · ")
            chipText.publish(gpu.name ?? "--")
            coresText.publish(
                GPUDevicePresentation.cores(count: gpu.coreCount, clusters: gpu.coreClusters))
        }
    }

    private static func color(for category: GPUWorkloadCategory) -> NSColor {
        switch category {
        case .aiML: return .systemPurple
        case .displayUI: return .systemBlue
        case .media: return .systemTeal
        case .other: return .systemGray
        }
    }

    private static func point(from s: SystemSample) -> SystemHistoryPoint {
        var point = SystemHistoryPoint(
            date: s.timestamp,
            pressurePercent: s.pressurePercent,
            appMemory: s.appMemory,
            wired: s.wired,
            compressed: s.compressed,
            cachedFiles: s.cachedFiles,
            swapUsed: s.swapUsed,
            cpuLoad: s.cpuLoad,
            gpuUtilization: s.gpuUtilization,
            gpuPowerWatts: s.gpuPowerWatts,
            gpuMemoryBytes: s.gpuMemoryBytes.map { Double($0) },
            gpuMemorySampleCount: s.gpuMemoryBytes == nil ? 0 : 1,
            gpuActiveResidency: s.gpuActiveResidency,
            gpuActiveSampleCount: s.gpuActiveResidency == nil ? 0 : 1,
            gpuReadBandwidthGBps: s.gpuReadBandwidthGBps,
            gpuReadBandwidthSampleCount: s.gpuReadBandwidthGBps == nil ? 0 : 1,
            gpuWriteBandwidthGBps: s.gpuWriteBandwidthGBps,
            gpuWriteBandwidthSampleCount: s.gpuWriteBandwidthGBps == nil ? 0 : 1,
            gpuTotalBandwidthGBps: s.gpuTotalBandwidthGBps,
            gpuTotalBandwidthSampleCount: s.gpuTotalBandwidthGBps == nil ? 0 : 1,
            anePowerWatts: s.reportedANEPowerWatts,
            anePowerSampleCount: s.reportedANEPowerWatts == nil ? 0 : 1,
            aneTimeMillisecondsPerSecond: s.aneTimeMillisecondsPerSecond,
            aneSampleIsPartial: s.aneSampleIsPartial,
            aneSampleCount: s.aneTimeMillisecondsPerSecond == nil ? 0 : 1
        )
        // Not in the memberwise call (it is at the type checker's limit). The
        // live Clock chart reads this column; without it, history loaded from
        // the database drew a line and every live tick appended a gap.
        point.gpuClockMHz = s.gpuClockMHz
        point.gpuClockSampleCount = s.gpuClockMHz == nil ? 0 : 1
        return point
    }

    private static func makeCardTemplates(feeds: [MetricCardFeed]) -> [MetricCardData] {
        var cards = [
            MetricCardData(
                label: "GPU",
                tint: .green,
                unit: .percent,
                yDomain: 0...100,
                help: "How busy the GPU is right now, 0 to 100. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "The share of each interval the GPU spent executing work, from the graphics driver's own device utilisation counter. It is the same figure Activity Monitor's GPU History shows.",
                    calculation:
                        "IOAccelerator `Device Utilization %`, read from the IORegistry once a second; the sparkline is the value over the selected range."
                )
            ),
            MetricCardData(
                label: "GPU power",
                tint: DiskStyle.read,
                unit: .watts,
                help: "Power drawn by the GPU, in watts. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "How much power the GPU block is drawing. On Apple silicon the GPU shares the chip's power budget with the CPU, so a busy GPU can throttle everything.",
                    calculation:
                        "The chip's GPU energy counter (IOReport `Energy Model`, the source powermetrics uses) differenced between ticks and divided by the elapsed time."
                )
            ),
            MetricCardData(
                label: "ANE time",
                tint: .purple,
                unit: .millisecondsPerSecond,
                help:
                    "Accounted Neural Engine time per second, not percent of compute capacity. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Milliseconds of Neural Engine work accounted by macOS per second. This is not a percentage of compute capacity or a power reading. Shared services prevent reliable per-app attribution. Partial readings are lower bounds; unavailable readings are not zero.",
                    calculation:
                        "The change in ANE time across unique resource groups, converted from Mach ticks to milliseconds and divided by elapsed time. Read at most once a second. New groups start with a baseline; missing groups make coverage partial."
                )
            ),
            MetricCardData(
                label: "GPU memory",
                tint: .teal,
                unit: .bytes,
                help: "Unified memory currently mapped for the GPU. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "How much of the unified memory is currently in use by GPU clients: textures, buffers, and, for AI runtimes, the model weights. It counts against the same RAM the CPU uses.",
                    calculation:
                        "IOAccelerator `In use system memory`; the allocated figure in the Device panel is the larger amount reserved to GPU clients including cached allocations."
                )
            ),
            MetricCardData(
                label: "GPU awake",
                tint: .orange,
                unit: .percent,
                yDomain: 0...100,
                help: "Time the GPU was powered and clocked, including waiting. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Time the GPU was awake, with power and its clock on. It can stay awake while waiting for work. A GPU that is 100% awake may be much less busy. The GPU card shows how busy it was.",
                    calculation:
                        "macOS IOReport gives the share of time in the OFF state. We subtract this from 100. If OFF is missing, the value is unknown. The chart uses saved readings. Old logs have no awake-time data."
                )
            ),
        ]
        cards.append(
            MetricCardData(
                label: "ANE power", tint: .pink, unit: .watts,
                help: "Reported Neural Engine power from the privileged helper. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "The Neural Engine's reported power draw in watts. This estimate comes from macOS power accounting and is separate from ANE Time. Zero watts is not proof that no inference ran.",
                    calculation:
                        "The privileged helper runs Apple's powermetrics with fixed one-second sampling. Reported ANE energy is divided by the actual sample duration. Missing or stale replies are unavailable, not zero. Elevated coverage is required."
                )))
        for index in cards.indices where index < feeds.count {
            cards[index].live = feeds[index]
        }
        return [cards[0], cards[1], cards[3], cards[4], cards[2], cards[5]]
    }
}

// MARK: - Clock-state bars

enum GPUBandwidthDirection: CaseIterable {
    case combined, read, write

    var title: String {
        switch self {
        case .combined: return t("Total")
        case .read: return t("Reads")
        case .write: return t("Writes")
        }
    }

    var color: Color {
        switch self {
        case .combined: return .teal
        case .read: return DiskStyle.read
        case .write: return DiskStyle.write
        }
    }

    var columns:
        (
            value: SystemHistoryWindow.Column, minimum: SystemHistoryWindow.Column,
            peak: SystemHistoryWindow.Column, count: SystemHistoryWindow.Column
        )
    {
        switch self {
        case .combined:
            return (
                .gpuTotalBandwidthGBps, .gpuTotalBandwidthMinimum, .gpuTotalBandwidthPeak,
                .gpuTotalBandwidthSampleCount
            )
        case .read:
            return (
                .gpuReadBandwidthGBps, .gpuReadBandwidthMinimum, .gpuReadBandwidthPeak,
                .gpuReadBandwidthSampleCount
            )
        case .write:
            return (
                .gpuWriteBandwidthGBps, .gpuWriteBandwidthMinimum, .gpuWriteBandwidthPeak,
                .gpuWriteBandwidthSampleCount
            )
        }
    }

    func histogram(in sample: GPUBandwidthSample?) -> GPUBandwidthHistogram? {
        switch self {
        case .combined: return sample?.combined
        case .read: return sample?.read
        case .write: return sample?.write
        }
    }
}

/// The history panel's bandwidth page: the three estimates as read-outs over
/// the chart, with the method behind the info button beside "Preview".
struct GPUBandwidthPanel: View {
    @ObservedObject var timeline: GPUTimelineStore
    @State private var showsExplanation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Estimated average").font(.caption.weight(.medium))
                Text("Preview")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("gpu.bandwidth.preview")
                Button {
                    showsExplanation = true
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("About estimated GPU bandwidth")
                .accessibilityLabel("About estimated GPU bandwidth")
                .popover(isPresented: $showsExplanation) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Estimated GPU bandwidth").font(.headline)
                        Text(
                            "macOS groups GPU traffic into bandwidth buckets. We weight each bucket's rate by its event count to find a mean. This estimates GB/s, not GPU load or exact bytes moved."
                        )
                        Text(
                            "The lowest bucket can include no traffic. If all events fall there, we cannot give a mean. The top bucket can include higher rates, so the estimate may be low."
                        )
                        Text("Source: IOReport PMP / DCS BW.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .frame(width: 360)
                }
                Spacer(minLength: 8)
            }
            GPUBandwidthSurface(feed: timeline.bandwidthFeed)
            LiveTrendChart(feed: timeline.bandwidthChartFeed, scrubbable: true)
                .frame(
                    minHeight: GPUHistoryPanel.chartHeight,
                    idealHeight: GPUHistoryPanel.chartHeight,
                    maxHeight: .infinity)
            TrendStatisticsCaption(model: timeline.bandwidthChartFeed.model)
        }
    }
}

final class GPUBandwidthFeed {
    private(set) var sample: GPUBandwidthSample?
    private var observers: [UUID: () -> Void] = [:]

    func publish(_ sample: GPUBandwidthSample?, at now: Date = Date()) {
        let current = sample.flatMap { $0.isFresh(at: now) ? $0 : nil }
        guard current != self.sample else { return }
        self.sample = current
        for observer in observers.values { observer() }
    }

    func observe(_ handler: @escaping () -> Void) -> UUID {
        let identifier = UUID()
        observers[identifier] = handler
        return identifier
    }

    func stopObserving(_ identifier: UUID) { observers.removeValue(forKey: identifier) }
}

struct GPUBandwidthSurface: NSViewRepresentable {
    let feed: GPUBandwidthFeed

    func makeNSView(context: Context) -> GPUBandwidthSurfaceView {
        let view = GPUBandwidthSurfaceView()
        view.attach(feed)
        return view
    }

    func updateNSView(_ view: GPUBandwidthSurfaceView, context: Context) {
        if view.feed !== feed { view.attach(feed) }
    }

    static func dismantleNSView(_ view: GPUBandwidthSurfaceView, coordinator: ()) { view.detach() }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: GPUBandwidthSurfaceView, context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width ?? 360,
            height: GPUBandwidthSurfaceView.height(showingNotes: nsView.showsNotes))
    }
}

final class GPUBandwidthSurfaceView: NSView {
    private(set) var feed: GPUBandwidthFeed?
    private var observation: UUID?
    private var headings: [NSTextField] = []
    private var values: [NSTextField] = []
    private var notes: [NSTextField] = []

    var displayedEstimates: [GPUBandwidthHistogram.AverageEstimate?] {
        GPUBandwidthDirection.allCases.map { $0.histogram(in: feed?.sample)?.estimatedAverage }
    }

    var displayedValues: [String] { values.map(\.stringValue) }
    var displayedNotes: [String] { notes.map(\.stringValue) }
    override var isFlipped: Bool { true }

    /// Heading and value per direction, plus a line for the notes only while
    /// one has something to say ("May include zero traffic" is the only note,
    /// and most samples have none), so no blank line sits above the chart.
    static func height(showingNotes: Bool) -> CGFloat { showingNotes ? 58 : 40 }

    private(set) var showsNotes = false

    init() {
        super.init(frame: .zero)
        for direction in GPUBandwidthDirection.allCases {
            let heading = NSTextField(labelWithString: direction.title)
            heading.font = .systemFont(ofSize: 12, weight: .medium)
            heading.textColor = NSColor(direction.color)
            let value = NSTextField(labelWithString: "")
            value.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            value.lineBreakMode = .byTruncatingTail
            let note = NSTextField(labelWithString: "")
            note.font = .systemFont(ofSize: 11)
            note.lineBreakMode = .byTruncatingTail
            note.isHidden = true
            for field in [heading, value, note] { addSubview(field) }
            headings.append(heading)
            values.append(value)
            notes.append(note)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(t("Estimated GPU bandwidth"))
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { detach() }

    func attach(_ feed: GPUBandwidthFeed) {
        detach()
        self.feed = feed
        observation = feed.observe { [weak self] in self?.refresh() }
        refresh()
    }

    func detach() {
        if let observation { feed?.stopObserving(observation) }
        observation = nil
        feed = nil
    }

    override func layout() {
        super.layout()
        let width = max(1, (bounds.width - 32) / 3)
        for index in values.indices {
            let horizontal = Double(index) * (width + 16)
            headings[index].frame = CGRect(x: horizontal, y: 0, width: width, height: 16)
            values[index].frame = CGRect(x: horizontal, y: 17, width: width, height: 22)
            notes[index].frame = CGRect(x: horizontal, y: 40, width: width, height: 16)
        }
    }

    private func refresh() {
        for (index, estimate) in displayedEstimates.enumerated() {
            let value: String
            let note: String
            if let estimate {
                if estimate.onlyLowestBin {
                    value = t("Below resolution")
                    note = t("May include zero traffic")
                } else {
                    value = t(
                        "~%@ GB/s",
                        estimate.gigabytesPerSecond.formatted(
                            .number.precision(.fractionLength(0...1))))
                    note = ""
                }
            } else {
                value = t("Unavailable")
                note = ""
            }
            values[index].stringValue = value
            values[index].font =
                estimate?.onlyLowestBin == false
                ? .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
                : .systemFont(ofSize: 12, weight: .medium)
            notes[index].stringValue = note
            notes[index].textColor = .secondaryLabelColor
            values[index].toolTip =
                headings[index].stringValue + ": " + value + (note.isEmpty ? "" : ". " + note)
        }
        setAccessibilityValue(values.compactMap(\.toolTip).joined(separator: ", "))
        // Re-measure only when the notes line comes or goes, never per tick.
        let notesShown = notes.contains { !$0.stringValue.isEmpty }
        if notesShown != showsNotes {
            showsNotes = notesShown
            for note in notes { note.isHidden = !notesShown }
            invalidateIntrinsicContentSize()
        }
    }
}

struct GPUClockStatesSection: View {
    let feed: GPUStatesFeed
    @State private var showsExplanation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("CLOCK STATES")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    showsExplanation = true
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("About GPU clock states")
                .accessibilityLabel("About GPU clock states")
                .popover(isPresented: $showsExplanation) {
                    GPUClockStatesExplanation()
                        .padding(16)
                        .frame(width: 360)
                }
            }
            // The one-line meaning lives in the info popover and the surface's
            // accessibility help, not under the bars.
            GPUStatesSurface(feed: feed)
        }
    }
}

struct GPUClockStatesExplanation: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("GPU clock states").font(.headline)
            definition(
                "OFF",
                "Time with the GPU powered down. A large OFF share is normal when little graphics work is needed."
            )
            definition(
                "Clock speeds",
                "Each bar is one speed level, slowest first, labelled with its clock from the chip's frequency table. Higher clocks finish work faster but use more power."
            )
            definition(
                "Time, not load",
                "A level at 25% means the GPU spent one quarter of the latest sample at that clock. It does not mean 25% of GPU capacity."
            )
            definition(
                "Reading the pattern",
                "macOS changes speed to balance work, power and heat. Low clocks alone do not mean the GPU is being throttled. The Limits page shows what set the clock."
            )
            Text(
                "Where the chip publishes no frequency table, the bars keep the driver's state names, P1 upwards."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func definition(_ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.semibold)
            Text(text)
        }
    }
}

/// The GPU's performance-state residency, for a small bar-per-state surface.
final class GPUStatesFeed {
    private(set) var states: [GPUPerformanceState] = []
    private(set) var activeResidency: Double?
    /// The most states this feed has published. The surface is sized to it,
    /// not to the latest list, so a tick with fewer states (or none) never
    /// shrinks the Device panel and grows it back a tick later.
    private(set) var rowCapacity = 0
    private var observers: [UUID: () -> Void] = [:]

    func publish(_ states: [GPUPerformanceState], active: Double?) {
        guard states != self.states || active != activeResidency else { return }
        self.states = states
        self.activeResidency = active
        rowCapacity = max(rowCapacity, states.count)
        for observer in observers.values { observer() }
    }

    func observe(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func stopObserving(_ id: UUID) {
        observers.removeValue(forKey: id)
    }
}

struct GPUStatesSurface: NSViewRepresentable {
    let feed: GPUStatesFeed

    func makeNSView(context: Context) -> GPUStatesSurfaceView {
        let view = GPUStatesSurfaceView()
        view.attach(feed)
        return view
    }

    func updateNSView(_ view: GPUStatesSurfaceView, context: Context) {
        if view.feed !== feed { view.attach(feed) }
    }

    static func dismantleNSView(_ view: GPUStatesSurfaceView, coordinator: ()) {
        view.detach()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: GPUStatesSurfaceView, context: Context
    )
        -> CGSize?
    {
        CGSize(
            width: proposal.width ?? 260,
            height: GPUStatesSurfaceView.height(forStates: feed.rowCapacity))
    }
}

final class GPUStatesSurfaceView: LiveSurfaceView {
    private(set) var feed: GPUStatesFeed?
    private var observation: UUID?
    private let labels = ChartLabelCache()
    private var shownCount = -1
    static let rowHeight: CGFloat = 16
    static let barInset: CGFloat = 44
    static let labelledBarInset: CGFloat = 66

    static func height(forStates count: Int) -> CGFloat {
        CGFloat(max(1, count + 1)) * rowHeight
    }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(t("GPU clock states"))
        setAccessibilityHelp(
            t(
                "Clock states are GPU speed levels. Percentages show time in each state in the latest sample, not GPU load or history-range averages."
            ))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { detach() }

    func attach(_ feed: GPUStatesFeed) {
        detach()
        self.feed = feed
        observation = feed.observe { [weak self] in self?.feedDidPublish() }
        feedDidPublish()
    }

    func detach() {
        if let feed, let observation { feed.stopObserving(observation) }
        observation = nil
        feed = nil
    }

    private func feedDidPublish() {
        guard let feed else { return }
        if feed.rowCapacity != shownCount {
            shownCount = feed.rowCapacity
            invalidateIntrinsicContentSize()
        }
        var readings = feed.states.map {
            ($0.frequencyMHz.map(GPUDevicePresentation.megahertz) ?? $0.name, $0.residency)
        }
        if let active = feed.activeResidency {
            readings.insert(("OFF", max(0, 100 - active)), at: 0)
        }
        setAccessibilityValue(
            readings.map {
                t("%1$@: %2$@ of the latest sample", $0.0, MetricUnit.percent.format($0.1))
            }.joined(separator: ", "))
        invalidateContent()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        labels.invalidate()
        invalidateContent()
    }

    override func paint(in context: CGContext, dirty: CGRect) {
        guard let feed else { return }
        var rows: [(String, Double, NSColor)] = []
        if let active = feed.activeResidency {
            rows.append(("OFF", max(0, 100 - active), .secondaryLabelColor))
        }
        // Label each state with its clock when the frequency table names it.
        let labelled = feed.states.contains { $0.frequencyMHz != nil }
        for state in feed.states {
            let name =
                state.frequencyMHz.map {
                    GPUDevicePresentation.megahertz($0)
                } ?? state.name
            rows.append((name, state.residency, .controlAccentColor))
        }
        let barInset = labelled ? Self.labelledBarInset : Self.barInset
        guard !rows.isEmpty else {
            labels.label("Reading the GPU\u{2026}", style: .axis).draw(at: .zero, in: context)
            return
        }
        let width = bounds.width
        let barWidth = max(1, width - barInset - 42)
        for (index, row) in rows.enumerated() {
            let y = CGFloat(index) * Self.rowHeight
            let name = labels.label(row.0, style: .legend)
            name.draw(at: CGPoint(x: 0, y: y + 2), in: context)
            let track = CGRect(x: barInset, y: y + 4, width: barWidth, height: 8)
            context.setFillColor(NSColor.secondaryLabelColor.withAlphaComponent(0.15).cgColor)
            context.addPath(
                CGPath(roundedRect: track, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.fillPath()
            let fill = CGRect(
                x: track.minX, y: track.minY,
                width: max(0, track.width * CGFloat(min(100, row.1) / 100)), height: track.height)
            if fill.width > 0 {
                context.setFillColor(row.2.cgColor)
                context.addPath(
                    CGPath(roundedRect: fill, cornerWidth: 4, cornerHeight: 4, transform: nil))
                context.fillPath()
            }
            let value = labels.label("\(Int(row.1.rounded()))%", style: .legend)
            value.draw(at: CGPoint(x: width - value.size.width, y: y + 2), in: context)
        }
    }
}

// MARK: - Category share bar

struct GPUShareSlice: Equatable {
    var name: String
    /// The category's summed GPU share, percent of one GPU. Shares overlap on
    /// the GPU, so this is a weight for the bar, not a device figure.
    var percent: Double
    /// Processes in the category that are using the GPU.
    var count: Int
    var color: NSColor
}

final class GPUShareFeed {
    private(set) var slices: [GPUShareSlice] = []
    private var observers: [UUID: () -> Void] = [:]

    func publish(_ slices: [GPUShareSlice]) {
        guard slices != self.slices else { return }
        self.slices = slices
        for observer in observers.values { observer() }
    }

    func observe(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func stopObserving(_ id: UUID) {
        observers.removeValue(forKey: id)
    }
}

struct GPUShareSurface: NSViewRepresentable {
    let feed: GPUShareFeed

    func makeNSView(context: Context) -> GPUShareSurfaceView {
        let view = GPUShareSurfaceView()
        view.attach(feed)
        return view
    }

    func updateNSView(_ view: GPUShareSurfaceView, context: Context) {
        if view.feed !== feed { view.attach(feed) }
    }

    static func dismantleNSView(_ view: GPUShareSurfaceView, coordinator: ()) {
        view.detach()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: GPUShareSurfaceView, context: Context
    )
        -> CGSize?
    {
        CGSize(
            width: proposal.width ?? 260,
            height: GPUShareSurfaceView.height(forSlices: feed.slices.count))
    }
}

final class GPUShareSurfaceView: LiveSurfaceView {
    private(set) var feed: GPUShareFeed?
    private var observation: UUID?
    private let labels = ChartLabelCache()
    private var shownCount = -1
    static let barHeight: CGFloat = 14
    static let rowHeight: CGFloat = 18

    static func height(forSlices count: Int) -> CGFloat {
        barHeight + 10 + CGFloat(max(1, count)) * rowHeight
    }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("GPU share by category")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { detach() }

    func attach(_ feed: GPUShareFeed) {
        detach()
        self.feed = feed
        observation = feed.observe { [weak self] in self?.feedDidPublish() }
        feedDidPublish()
    }

    func detach() {
        if let feed, let observation { feed.stopObserving(observation) }
        observation = nil
        feed = nil
    }

    private func feedDidPublish() {
        guard let feed else { return }
        if feed.slices.count != shownCount {
            shownCount = feed.slices.count
            invalidateIntrinsicContentSize()
        }
        setAccessibilityValue(
            feed.slices.map { "\($0.name) \(Int($0.percent.rounded())) percent" }
                .joined(separator: ", "))
        invalidateContent()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        labels.invalidate()
        invalidateContent()
    }

    override func paint(in context: CGContext, dirty: CGRect) {
        guard let feed, !feed.slices.isEmpty else {
            labels.label("Waiting for the first scan\u{2026}", style: .axis).draw(
                at: .zero, in: context)
            return
        }
        let total = feed.slices.reduce(0.0) { $0 + $1.percent }
        let bar = CGRect(x: 0, y: 0, width: bounds.width, height: Self.barHeight)
        context.saveGState()
        context.addPath(CGPath(roundedRect: bar, cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.clip()
        context.setFillColor(NSColor.secondaryLabelColor.withAlphaComponent(0.12).cgColor)
        context.fill(bar)
        if total > 0 {
            var x: CGFloat = 0
            for slice in feed.slices where slice.percent > 0 {
                let width = bounds.width * CGFloat(slice.percent / total)
                context.setFillColor(slice.color.cgColor)
                context.fill(CGRect(x: x, y: 0, width: width, height: Self.barHeight))
                x += width
            }
        }
        context.restoreGState()

        for (index, slice) in feed.slices.enumerated() {
            let y = Self.barHeight + 10 + CGFloat(index) * Self.rowHeight
            context.setFillColor(slice.color.cgColor)
            context.addPath(
                CGPath(
                    roundedRect: CGRect(x: 0, y: y + 3, width: 9, height: 9), cornerWidth: 2,
                    cornerHeight: 2, transform: nil))
            context.fillPath()
            labels.label(slice.name, style: .legendName).draw(at: CGPoint(x: 14, y: y), in: context)
            let share = total > 0 ? slice.percent / total * 100 : 0
            // One key per grammatical number. The plural "es" used to be passed in
            // as an argument, which cannot survive translation: it surfaced verbatim
            // in the middle of the Chinese sentence.
            let text: String
            if slice.count == 0 {
                text = t("idle")
            } else if slice.count == 1 {
                text = t("%@%% of busy time · 1 process", String(format: "%.0f", share))
            } else {
                text = t(
                    "%1$@%% of busy time · %2$@ processes", String(format: "%.0f", share),
                    String(slice.count))
            }
            let value = labels.label(text, style: .legend)
            value.draw(at: CGPoint(x: bounds.width - value.size.width, y: y + 1), in: context)
        }
    }
}
