import AppKit
import Combine
import MacPerfMonitorCore
import MacPerfMonitorRemote
import SwiftUI
import UniformTypeIdentifiers

struct DataExplorerView: View {
    @ObservedObject var explorer: DataExplorerModel
    @Environment(\.samplerModel) private var sampler
    @EnvironmentObject private var monitor: MonitorSelection
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var remote: RemoteMonitoring
    let onImport: (ImportedTrace) -> Void
    var onLegacy: () -> Void = {}

    @State private var sourcePane = 0
    @State private var inspectorPane = 0
    @State private var processRank = ExplorerProcessRank.cpu
    @State private var showDate = false
    @State private var requestedTime = Date()
    @State private var requestedSeconds = 0
    @State private var showExport = false
    @State private var importError: String?
    @State private var errorTitle = t("Could not open trace")
    @State private var openingTrace = false
    /// Read only to carry the old grid toggle over: grid off becomes
    /// "Fit to window, one column" until a layout is picked.
    @AppStorage("explorer.chartGrid") private var chartGrid = true
    @AppStorage("explorer.chartLayout") private var chartLayoutRaw = ""

    private var chartLayout: ExplorerChartLayout {
        ExplorerChartLayout(rawValue: chartLayoutRaw) ?? (chartGrid ? .fit : .fitOneColumn)
    }

    var body: some View {
        VStack(spacing: 0) {
            Steady(key: toolbarKey) { toolbar }
                .equatable()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    sidebar.frame(width: geometry.size.width >= 1100 ? 226 : 198)
                    Divider()
                    VStack(spacing: 0) {
                        timelineHeader
                        Divider()
                        chartWorkspace
                        if explorer.showsInspector, geometry.size.width < 1100 {
                            Divider()
                            inspector(isWide: true).frame(height: 210)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    if explorer.showsInspector, geometry.size.width >= 1100 {
                        Divider()
                        inspector(isWide: false).frame(width: 300)
                    }
                }
            }
            Divider()
            statusBar
        }
        .onAppear {
            sampler?.addGPUConsumer()
            sampler?.addProcessConsumer()
            remote.setExplorerVisible(true)
            // Empty when Compare was turned off elsewhere in the meantime.
            explorer.compare(remote.isComparing ? comparedMacs : [])
            explorer.start(source: source, identities: monitor.identities)
            openRemoteEvidence()
        }
        .onChange(of: appState.remoteInvestigation?.mac) { _, _ in openRemoteEvidence() }
        .onDisappear {
            explorer.stop()
            remote.setExplorerVisible(false)
            sampler?.removeGPUConsumer()
            sampler?.removeProcessConsumer()
        }
        .onChange(of: explorer.selectedLaneID) { _, lane in
            processRank = ExplorerProcessRank(lane: lane)
        }
        .onChange(of: monitor.identities) { _, identities in explorer.setSelection(identities) }
        .onChange(of: shown) { _, _ in showChosenMacs() }
        .onChange(of: explorer.processQuery) { _, _ in explorer.search(debounce: true) }
        .onReceive(
            sampler?.liveTick.eraseToAnyPublisher() ?? Empty<Void, Never>().eraseToAnyPublisher()
        ) { _ in
            if appState.mainWindowVisible { explorer.tick() }
        }
        .sheet(isPresented: $showExport) {
            if let sampler {
                TraceExportSheet(
                    currentView: explorer.domain, preselected: monitor.identities,
                    recorded: explorer.selectedProcesses,
                    initialResolution: explorer.sourceTier == .raw
                        ? .full : (explorer.sourceTier == .minute ? .standard : .coarse)
                )
                .environmentObject(sampler)
            }
        }
        .alert(
            errorTitle,
            isPresented: Binding(
                get: { importError != nil }, set: { if !$0 { importError = nil } })
        ) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .accessibilityIdentifier("explorer.workspace")
    }

    // MARK: Which Macs

    /// What the charts show, so a change of Mac or of the ticked Macs is one
    /// value to watch.
    private struct Shown: Equatable {
        var mac: Fingerprint?
        var isComparing: Bool
        var compared: [String]
    }

    private var shown: Shown {
        Shown(
            mac: remote.selectedMac?.id, isComparing: remote.isComparing,
            compared: comparedMacs.map(\.id))
    }

    private var isLocal: Bool { remote.selectedMac == nil && !remote.isComparing }

    private var source: (any ExplorerSource)? { remote.selectedMac ?? sampler }

    private var comparedMacs: [ComparedMac] {
        guard remote.isComparing else { return [] }
        var macs: [ComparedMac] = []
        if remote.comparesThisMac, let sampler {
            macs.append(
                ComparedMac(
                    id: ExplorerMacs.thisMacID, name: t("This Mac"), chip: ThisMac.chip,
                    source: sampler))
        }
        return macs
            + remote.comparedMacs.map {
                ComparedMac(
                    id: $0.id.description, name: $0.name, chip: $0.record.chip, source: $0)
            }
    }

    private func showChosenMacs() {
        if !isLocal, inspectorPane == 2 { inspectorPane = 0 }
        if remote.isComparing {
            sourcePane = 0
            inspectorPane = 0
            explorer.compare(comparedMacs)
        } else if explorer.isComparing || !explorer.isReading(from: source) {
            explorer.compare([])
            explorer.switchSource(to: source, identities: monitor.identities)
        }
    }

    /// Opens the evidence for another Mac's warning, on that Mac.
    private func investigate(_ alert: MacPerfMonitorCore.Alert, on mac: RemoteMac) {
        guard let request = AlertInvestigation(alerts: [alert]) else { return }
        investigate(request, on: mac)
    }

    /// Follows a click on another Mac's notification.
    private func openRemoteEvidence() {
        guard let pending = appState.remoteInvestigation, remote.selectedMac?.id == pending.mac,
            let mac = remote.selectedMac
        else { return }
        appState.remoteInvestigation = nil
        investigate(pending.request, on: mac)
    }

    /// Leaves the comparison for one of its Macs, keeping the period, the chart
    /// and any pinned time, to find what it was doing.
    private func openAlone(_ id: String) {
        guard let source = comparedMacs.first(where: { $0.id == id })?.source else { return }
        let lane = explorer.selectedLaneID
        let pinned = explorer.cursor.pinned ? explorer.cursor.date : nil
        let mac = remote.macs.first { $0.id.description == id }
        remote.setComparing(false)
        remote.select(mac?.id)
        explorer.compare([])
        explorer.switchSource(to: source, identities: monitor.identities)
        explorer.showLane(lane)
        explorer.selectedLaneID = lane
        if let pinned { explorer.inspect(pinned) }
    }

    private func investigate(_ request: AlertInvestigation, on mac: RemoteMac) {
        for identity in mac.selection.identities { mac.selection.remove(identity) }
        for identity in request.identities { mac.selection.add(identity) }
        remote.select(mac.id)
        // The switch clears what was on screen, so it has to come first.
        inspectorPane = 0
        explorer.compare([])
        explorer.switchSource(to: mac, identities: request.identities)
        explorer.investigate(request)
    }

    /// Everything the toolbar shows. Live readings change none of it.
    private var toolbarKey: [AnyHashable] {
        [
            explorer.span.rounded(), explorer.followsLive, explorer.loading,
            explorer.lanes.isEmpty,
            explorer.showsInspector, monitor.identities, isLocal, chartLayout, showDate,
            requestedTime, requestedSeconds, openingTrace,
        ]
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                navigationControls
                Spacer(minLength: 4)
                workspaceControls
            }
            VStack(alignment: .leading, spacing: 8) {
                navigationControls
                workspaceControls
            }
        }
        .controlSize(.small)
    }

    private var navigationControls: some View {
        HStack(spacing: 5) {
            tool("Earlier", icon: "chevron.left", key: (.leftArrow, [.command, .option], "⌥⌘←")) {
                explorer.pan(-0.8)
            }
            tool("Later", icon: "chevron.right", key: (.rightArrow, [.command, .option], "⌥⌘→")) {
                explorer.pan(0.8)
            }
            .disabled(explorer.followsLive)
            Menu {
                ForEach(HistoryWindow.allCases) { window in
                    Button(window.label) { explorer.chooseWindow(window) }
                }
            } label: {
                Text(TrendStatistics.duration(explorer.span)).monospacedDigit().frame(minWidth: 58)
            }
            .help("Visible time window")
            tool("Go to time", icon: "calendar") {
                requestedTime = explorer.cursor.date ?? explorer.domain.upperBound
                requestedSeconds = Calendar.current.component(.second, from: requestedTime)
                showDate = true
            }
            .popover(isPresented: $showDate) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Go to time").font(.headline)
                    DatePicker(
                        "Date and time", selection: $requestedTime, in: ...Date(),
                        displayedComponents: [.date, .hourAndMinute])
                    Stepper("Seconds: \(requestedSeconds)", value: $requestedSeconds, in: 0...59)
                    HStack {
                        Spacer()
                        Button("Go") {
                            let minute =
                                Calendar.current.dateInterval(of: .minute, for: requestedTime)?
                                .start ?? requestedTime
                            explorer.showTime(
                                min(Date(), minute.addingTimeInterval(Double(requestedSeconds))))
                            showDate = false
                        }.keyboardShortcut(.defaultAction)
                    }
                }.padding(18).frame(width: 330)
            }
            tool("Zoom in", icon: "plus.magnifyingglass", key: ("=", .command, "⌘=")) {
                explorer.zoom(0.5)
            }
            tool("Zoom out", icon: "minus.magnifyingglass", key: ("-", .command, "⌘-")) {
                explorer.zoom(2)
            }
            Button {
                explorer.toggleLive()
            } label: {
                Label(
                    explorer.followsLive ? "Live" : "Resume live",
                    systemImage: explorer.followsLive ? "pause.fill" : "play.fill"
                )
                .frame(minWidth: 78)
            }
            .tint(explorer.followsLive ? .green : .accentColor)
            .keyboardShortcut("l", modifiers: [.command, .option])
            .help(
                Text(explorer.followsLive ? "Pause live" : "Resume live") + Text(verbatim: "  ⌥⌘L")
            )
            .accessibilityIdentifier("explorer.live")
        }
    }

    private var workspaceControls: some View {
        HStack(spacing: 6) {
            layoutMenu
            tool("Refresh", icon: "arrow.clockwise", key: ("r", .command, "⌘R")) {
                explorer.refresh()
            }
            .disabled(explorer.loading)
            tool("Inspector", icon: "sidebar.right", key: ("i", [.command, .option], "⌥⌘I")) {
                explorer.showsInspector.toggle()
            }
            Menu {
                Button("Export visible data", systemImage: "tablecells") { exportCSV() }
                    .disabled(explorer.lanes.isEmpty)
                Button("Export process trace", systemImage: "square.and.arrow.up") {
                    showExport = true
                }
                .disabled(monitor.identities.isEmpty || sampler == nil || !isLocal)
                Button("Import trace", systemImage: "square.and.arrow.down") { importTrace() }
                    .disabled(openingTrace)
                Divider()
                Button("Process monitor", systemImage: "chart.xyaxis.line", action: onLegacy)
                    .disabled(!isLocal)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 24, height: 22)
                    .accessibilityLabel("Data and tools")
            }
            .menuStyle(.borderlessButton)
            .help("Data and tools")
        }
    }

    /// Fit to window, or a fixed number of charts per screen: fewer means
    /// bigger charts and more scrolling, more means smaller charts.
    private var layoutMenu: some View {
        Menu {
            Picker(
                "Chart layout",
                selection: Binding(
                    get: { chartLayout }, set: { chartLayoutRaw = $0.rawValue })
            ) {
                ForEach(ExplorerChartLayout.fitted) { layout in
                    Label(layout.title, systemImage: layout.icon).tag(layout)
                }
                Section("Charts per screen") {
                    ForEach(ExplorerChartLayout.fixed) { layout in
                        Label(layout.title, systemImage: layout.icon).tag(layout)
                    }
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: chartLayout.icon).frame(width: 24, height: 22)
                .accessibilityLabel("Chart layout")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Chart layout")
        .accessibilityIdentifier("explorer.chartLayout")
    }

    private func tool(
        _ title: LocalizedStringKey, icon: String,
        key: (KeyEquivalent, EventModifiers, String)? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 24, height: 22)
        }
        .keyboardShortcut(key.map { KeyboardShortcut($0.0, modifiers: $0.1) })
        .help(key.map { Text(title) + Text(verbatim: "  \($0.2)") } ?? Text(title))
        .accessibilityLabel(title)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ExplorerMacsSection(explorer: explorer) { mac, alert in investigate(alert, on: mac) }
            Divider()
            if remote.isComparing {
                Text("Processes belong to one Mac, so only machine charts are compared.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(10)
            } else {
                Picker("Sources", selection: $sourcePane) {
                    Text("Metrics").tag(0)
                    Text("Processes").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
            }
            if sourcePane == 0 {
                Steady(key: [explorer.enabled, explorer.sourceQuery, explorer.isComparing]) {
                    metricSources
                }
                .equatable()
            } else {
                processSources
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var metricSources: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Filter metrics", text: $explorer.sourceQuery)
                .textFieldStyle(.roundedBorder).padding(.horizontal, 10)
            Menu {
                Button("Overview") { explorer.preset(nil) }
                ForEach(ExplorerSourceGroup.allCases) { group in
                    Button(group.title) { explorer.preset(group) }
                }
            } label: {
                Label("Views", systemImage: "line.3.horizontal.decrease")
            }.padding(.horizontal, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(ExplorerSourceGroup.allCases) { group in
                        let definitions = explorer.definitions.filter {
                            $0.group == group
                                && (explorer.sourceQuery.isEmpty
                                    || $0.title.localizedCaseInsensitiveContains(
                                        explorer.sourceQuery))
                        }
                        if !definitions.isEmpty {
                            VStack(alignment: .leading, spacing: 7) {
                                Label(group.title, systemImage: group.icon)
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(definitions) { definition in
                                    Toggle(
                                        definition.title,
                                        isOn: Binding(
                                            get: { explorer.enabled.contains(definition.id) },
                                            set: { _ in explorer.toggleLane(definition.id) })
                                    )
                                    .toggleStyle(.checkbox)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("explorer.metric.\(definition.id)")
                                }
                            }
                        }
                    }
                }.padding(12)
            }
        }
    }

    private var processSources: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name or PID", text: $explorer.processQuery)
                .textFieldStyle(.roundedBorder).padding(.horizontal, 10)
            Text(
                t(
                    "Compared: %1$@ of %2$@", String(monitor.identities.count),
                    String(monitor.capacity))
            )
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
            if !explorer.selectedProcesses.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(explorer.selectedProcesses) { process in
                        HStack(spacing: 6) {
                            Circle().fill(explorer.color(for: process.id)).frame(
                                width: 7, height: 7)
                            Text(process.name).font(.caption).lineLimit(1)
                            Spacer(minLength: 0)
                            Button {
                                monitor.remove(process.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain).help("Remove from comparison")
                        }
                    }
                }.padding(.horizontal, 12)
                Divider()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(explorer.searchResults) { process in
                        Button {
                            monitor.toggle(process.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(
                                    systemName: monitor.contains(process.id)
                                        ? "checkmark.circle.fill" : "plus.circle"
                                )
                                .foregroundStyle(
                                    monitor.contains(process.id)
                                        ? explorer.color(for: process.id) : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(process.name).font(.callout).lineLimit(1).truncationMode(
                                        .middle)
                                    Text(t("PID %@", String(process.id.pid)))
                                        .font(.caption2.monospacedDigit()).foregroundStyle(
                                            .secondary)
                                    Text(
                                        process.lastSeen,
                                        format: .dateTime.month(.abbreviated).day().hour().minute()
                                    )
                                    .font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(monitor.isFull && !monitor.contains(process.id))
                        .help(process.executablePath ?? process.name)
                    }
                    if explorer.searchResults.isEmpty {
                        Text("No recorded processes in this window")
                            .font(.caption).foregroundStyle(.secondary).padding(12)
                    }
                }
            }
        }
    }

    private var timelineHeader: some View {
        HStack(spacing: 8) {
            if let mac = remote.selectedMac {
                ExplorerMacLabel(mac: mac)
            } else if remote.isComparing {
                Label(
                    t("Comparing %@ Macs", String(explorer.compared.count)),
                    systemImage: "desktopcomputer"
                )
                .font(.caption.weight(.semibold))
            }
            Text(
                TrendStatistics.intervalText(
                    start: explorer.domain.lowerBound.timeIntervalSinceReferenceDate,
                    end: explorer.domain.upperBound.timeIntervalSinceReferenceDate)
            )
            .font(.caption.monospacedDigit())
            .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if explorer.loading || explorer.preparing { ProgressView().controlSize(.mini) }
            ExplorerTimeSteps(explorer: explorer, cursor: explorer.cursor)
            if explorer.focusedLaneID != nil {
                Button("All charts") { explorer.focusedLaneID = nil }.controlSize(.small)
            }
        }
        .padding(.horizontal, 14).frame(height: 38)
    }

    /// The lanes on screen: the focused one alone, or every enabled lane.
    private var visibleLanes: [ExplorerLane] {
        explorer.lanes.filter {
            (explorer.focusedLaneID == nil || $0.id == explorer.focusedLaneID)
                && !($0.definition.isProcess && monitor.identities.isEmpty)
        }
    }

    /// Process charts are ticked but there is no process to draw in them. One
    /// line says so, rather than an empty chart for each.
    private var needsProcesses: Bool {
        monitor.identities.isEmpty && explorer.focusedLaneID == nil
            && explorer.lanes.contains(where: \.definition.isProcess)
    }

    private static let processPromptHeight: CGFloat = 38

    private var processPrompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "cpu").foregroundStyle(.secondary)
            Text("Choose processes to chart them beside the machine.")
                .foregroundStyle(.secondary).lineLimit(1)
            Button("Choose Processes") { sourcePane = 1 }.controlSize(.small)
            Spacer(minLength: 0)
        }
        .font(.caption).padding(.horizontal, 14).frame(height: Self.processPromptHeight)
    }

    private var chartWorkspace: some View {
        GeometryReader { geometry in
            let reserved =
                (explorer.error == nil ? 0 : Self.errorBannerHeight)
                + (needsProcesses ? Self.processPromptHeight : 0)
            let layout = ExplorerLaneLayout(
                count: visibleLanes.count, size: geometry.size, layout: chartLayout,
                focused: explorer.focusedLaneID != nil, reserved: reserved)
            let rows = (visibleLanes.count + layout.columns - 1) / layout.columns
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        errorBanner
                        // A short last row shares its width, so no cell is empty.
                        let lanes = visibleLanes
                        ForEach(
                            Array(stride(from: 0, to: lanes.count, by: layout.columns)), id: \.self
                        ) { first in
                            HStack(spacing: 0) {
                                ForEach(lanes[first..<min(first + layout.columns, lanes.count)]) {
                                    laneCell($0, height: layout.laneHeight)
                                }
                            }
                        }
                        if needsProcesses { processPrompt }
                        if explorer.lanes.isEmpty {
                            ContentUnavailableView(
                                "No metrics selected", systemImage: "chart.xyaxis.line"
                            )
                            .frame(minHeight: 280)
                        }
                    }
                    // Exact, because the stack only estimates it. The charts fill the
                    // view, so an estimate a little too tall shows the scroll bar, which
                    // corrects the estimate, which hides the bar again, without end.
                    .frame(
                        height: rows == 0 ? nil : CGFloat(rows) * layout.laneHeight + reserved,
                        alignment: .top)
                }
                // The chart the inspector describes is never out of sight.
                .onChange(
                    of: [explorer.selectedLaneID] + visibleLanes.map(\.id), initial: true
                ) { _, ids in
                    let id = ids[0]
                    guard let index = visibleLanes.firstIndex(where: { $0.id == id }) else {
                        return
                    }
                    scroller.scrollTo(index / layout.columns * layout.columns)
                }
            }
        }
        .accessibilityIdentifier("explorer.charts")
        .opacity(explorer.loading || explorer.preparing ? 0.45 : 1)
    }

    /// A lane and its divider at the height the layout gives every lane.
    private func laneCell(_ lane: ExplorerLane, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            laneView(lane)
            Divider()
        }
        .frame(height: height)
    }

    /// Room the error banner takes above the lanes when it shows.
    private static let errorBannerHeight: CGFloat = 52

    @ViewBuilder private var errorBanner: some View {
        if let error = explorer.error {
            HStack {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    .lineLimit(1).help(error)
                Spacer()
                Button("Retry") { explorer.refresh() }
            }
            .foregroundStyle(.orange).padding(.horizontal, 16)
            .frame(height: Self.errorBannerHeight)
        }
    }

    /// Offers the other scale when the lane's axis left a spike off the top,
    /// or was switched to show it.
    @ViewBuilder private func scaleControl(_ lane: ExplorerLane) -> some View {
        if let peak = lane.feed.model.outlierPeak {
            if explorer.fullScaleLaneIDs.contains(lane.id) {
                Button {
                    explorer.toggleFullScale(lane.id)
                } label: {
                    Label("Fit scale", systemImage: "arrow.down.to.line").font(.caption2)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Fit the axis to the rest of the data")
            } else if let top = lane.feed.model.yDomain?.upperBound, peak > top {
                Button {
                    explorer.toggleFullScale(lane.id)
                } label: {
                    Label(
                        t("Peak %@ off scale", lane.definition.unit.format(peak)),
                        systemImage: "arrow.up.to.line"
                    ).font(.caption2).lineLimit(1)
                }
                .buttonStyle(.plain).foregroundStyle(.orange)
                .help("Show full scale")
            }
        }
    }

    /// In a comparison, each chart draws the Macs in the order they are listed.
    private func highlightMac(at index: Int, isOver: Bool) {
        guard explorer.compared.indices.contains(index) else { return }
        explorer.highlight(explorer.compared[index].id, isOver: isOver)
    }

    private func laneView(_ lane: ExplorerLane) -> some View {
        let isSingle = lane.feed.model.series.count == 1
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    explorer.selectedLaneID = lane.id
                    explorer.showsInspector = true
                    inspectorPane = 0
                } label: {
                    Label(lane.definition.title, systemImage: lane.definition.group.icon)
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                }.buttonStyle(.plain).help("Show this chart in the inspector")
                Spacer(minLength: 0)
                scaleControl(lane)
                if explorer.isComparing { seriesPicker(lane) }
                if isSingle {
                    ExplorerLaneValues(
                        lane: lane, showsNames: explorer.isComparing || lane.definition.isProcess,
                        revision: explorer.revision, cursor: explorer.cursor,
                        highlight: highlightMac
                    )
                    .font(.callout.weight(.semibold))
                }
                Button {
                    explorer.focusedLaneID = explorer.focusedLaneID == lane.id ? nil : lane.id
                    explorer.selectedLaneID = lane.id
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(
                        width: 20, height: 20)
                }.buttonStyle(.plain).foregroundStyle(.secondary).help("Focus chart")
                    .accessibilityLabel("Focus chart")
            }
            if !isSingle, !lane.feed.model.series.isEmpty {
                ExplorerLaneValues(
                    lane: lane, showsNames: true, revision: explorer.revision,
                    cursor: explorer.cursor, highlight: highlightMac
                )
                .font(.caption)
            }
            Group {
                ExplorerTrendChart(
                    feed: lane.feed, cursor: explorer.cursor,
                    allowsInspection: !explorer.loading && !explorer.preparing,
                    onZoom: { factor, fraction in explorer.zoom(factor, anchorFraction: fraction) }
                ) { date in
                    explorer.selectedLaneID = lane.id
                    if inspectorPane == 2 { inspectorPane = 0 }
                    explorer.inspect(date)
                }
                // The lane's height comes from `ExplorerLaneLayout`; the chart
                // takes whatever its title and legend leave.
                .frame(minHeight: 80, maxHeight: .infinity)
                .accessibilityIdentifier("explorer.chart.\(lane.id)")
                if lane.feed.model.series.allSatisfy({
                    !$0.column.values.contains(where: \.isFinite)
                }) {
                    Text("No recorded data in this window")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(explorer.selectedLaneID == lane.id ? Color.accentColor.opacity(0.035) : .clear)
    }

    /// A comparison draws one line for each Mac, so a chart with several
    /// series shows one of them.
    @ViewBuilder private func seriesPicker(_ lane: ExplorerLane) -> some View {
        if case .system(let fields) = lane.definition.source, fields.count > 1 {
            Picker(
                "Series",
                selection: Binding(
                    get: { explorer.comparedSeries[lane.id] ?? 0 },
                    set: { explorer.compareSeries($0, in: lane.id) })
            ) {
                ForEach(Array(fields.enumerated()), id: \.offset) { index, field in
                    Text(field.name).tag(index)
                }
            }
            .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
        }
    }

    private func inspector(isWide: Bool) -> some View {
        VStack(spacing: 0) {
            if !explorer.isComparing {
                Picker("Inspector", selection: $inspectorPane) {
                    Text("Values").tag(0)
                    Text("Processes").tag(1)
                    // The inventory is read on this Mac.
                    if isLocal { Text("Hardware").tag(2) }
                }.pickerStyle(.segmented).labelsHidden().padding(10)
            }
            if inspectorPane == 0 {
                ExplorerValueInspector(
                    explorer: explorer, monitor: monitor, cursor: explorer.cursor,
                    isWide: isWide, openMac: openAlone
                ) { inspectorPane = 1 }
            } else if inspectorPane == 1 {
                processInspector
            } else {
                ExplorerHardwareInspector(hardware: .shared)
            }
        }
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.3))
    }

    private var processInspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let date = explorer.observationTime {
                    Text(date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                        .font(.caption.monospacedDigit())
                } else {
                    Text("No time selected").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    explorer.inspect(explorer.cursor.date ?? explorer.domain.upperBound)
                } label: {
                    Image(systemName: "scope").frame(width: 24, height: 22)
                }.help("Inspect processes at cursor")
            }.padding(.horizontal, 12)
            Picker("Order", selection: $processRank) {
                ForEach(ExplorerProcessRank.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).controlSize(.small).padding(.horizontal, 12)
            if explorer.inspecting { ProgressView().controlSize(.small) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(processRank.ordered(explorer.observations)) { observation in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(observation.process.name).font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Button {
                                    monitor.toggle(observation.id)
                                } label: {
                                    Image(
                                        systemName: monitor.contains(observation.id)
                                            ? "checkmark.circle.fill" : "plus.circle")
                                }
                                .buttonStyle(.plain)
                                .disabled(monitor.isFull && !monitor.contains(observation.id))
                                .help("Compare process")
                            }
                            HStack {
                                Text(t("PID %@", String(observation.id.pid)))
                                Spacer()
                                Text(
                                    observation.point.values[.cpu].map(ExplorerUnit.percent.format)
                                        ?? "--")
                                Text(
                                    observation.point.values[.footprint].map(
                                        ExplorerUnit.bytes.format) ?? "--")
                            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            Text(observation.point.date, format: .dateTime.hour().minute().second())
                                .font(.caption2).foregroundStyle(.tertiary)
                            DisclosureGroup("Details") {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(
                                        observation.process.executablePath
                                            ?? observation.process.name
                                    )
                                    .font(.caption).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    Text(
                                        t(
                                            "Started: %@",
                                            observation.id.startTime.formatted(
                                                date: .abbreviated, time: .standard))
                                    )
                                    .font(.caption2).foregroundStyle(.secondary)
                                    ForEach(ExplorerProcessMetric.allCases, id: \.self) { metric in
                                        if let value = observation.point.values[metric] {
                                            HStack(alignment: .firstTextBaseline) {
                                                Text(ExplorerMetrics.processTitle(metric))
                                                    .foregroundStyle(.secondary)
                                                Spacer(minLength: 8)
                                                Text(rawProcessValue(value, metric: metric))
                                                    .monospacedDigit()
                                            }.font(.caption2)
                                        }
                                    }
                                }.padding(.top, 6)
                            }.font(.caption)
                        }
                        .padding(12)
                        .help(observation.process.executablePath ?? observation.process.name)
                        Divider()
                    }
                    if explorer.observationTime != nil, !explorer.inspecting,
                        explorer.observations.isEmpty
                    {
                        Text("No recent process observations at this time")
                            .font(.caption).foregroundStyle(.secondary).padding(12)
                    }
                }
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if let mac = remote.selectedMac {
                ExplorerFollowState(
                    mac: mac, followsLive: explorer.followsLive, newest: explorer.newestReading)
            } else {
                ExplorerFollowLabel(followsLive: explorer.followsLive)
            }
            Text(t("%@ charts", String(visibleLanes.count)))
            if let mac = remote.selectedMac { ExplorerMacNotes(mac: mac) }
            Spacer(minLength: 8)
            if explorer.isComparing {
                if !explorer.comparisonProblems.isEmpty {
                    Label(
                        t("Macs not answering: %@", String(explorer.comparisonProblems.count)),
                        systemImage: "wifi.slash"
                    )
                    .foregroundStyle(.orange)
                    .help(explorer.comparisonProblems.values.sorted().joined(separator: "\n"))
                }
            } else if !explorer.hasHistory {
                Text("History unavailable; live samples only")
            } else if !explorer.usesRecordedHistory {
                Text("Live samples, not recorded")
            }
            // Live charts say how new they are; this is for a fixed window.
            if !explorer.followsLive, let loadedAt = explorer.loadedAt {
                Text(t("Loaded %@", loadedAt.formatted(.dateTime.hour().minute().second())))
            }
        }
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 28)
    }

    private func importTrace() {
        errorTitle = t("Could not open trace")
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [TraceFileType.utType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openingTrace = true
        TraceFileLoader.load(url) { result in
            openingTrace = false
            switch result {
            case .success(let trace): onImport(trace)
            case .failure(let error): importError = error.localizedDescription
            }
        }
    }

    private func exportCSV() {
        errorTitle = t("Export failed")
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Explorer.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let models = explorer.lanes
            .filter { explorer.focusedLaneID == nil || $0.id == explorer.focusedLaneID }
            .map { ($0.definition.title, $0.feed.model) }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ExplorerCSV.encode(models).write(to: url, atomically: true, encoding: .utf8)
            } catch {
                DispatchQueue.main.async { importError = error.localizedDescription }
            }
        }
    }

    private func rawProcessValue(_ value: Double, metric: ExplorerProcessMetric) -> String {
        switch metric {
        case .diskRead, .diskWrite: return ExplorerUnit.bytes.format(value)
        case .energyTotal, .cpuUser, .cpuSystem:
            return ExplorerMetrics.processUnit(metric).format(value / 1_000_000_000)
        default: return ExplorerMetrics.processUnit(metric).format(value)
        }
    }
}

/// Content that is redrawn only when `key` changes. Explorer publishes several
/// times a second, and most of what surrounds the charts does not change then.
private struct Steady<Content: View>: View, Equatable {
    let key: [AnyHashable]
    @ViewBuilder let content: () -> Content

    var body: some View { content() }

    nonisolated static func == (first: Self, second: Self) -> Bool { first.key == second.key }
}

/// What was busiest at the pinned time, by the measure the chosen chart is
/// about. One click on a chart shows it, one more charts the process.
private struct ExplorerTopProcesses: View {
    @ObservedObject var explorer: DataExplorerModel
    @ObservedObject var monitor: MonitorSelection
    let lane: ExplorerLane
    let showAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let rank = ExplorerProcessRank(lane: lane.id)
            if explorer.observationTime == nil {
                Label(
                    "Click a chart to see which processes were busiest at that moment.",
                    systemImage: "cursorarrow.click"
                )
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text(t("Busiest by %@", rank.title))
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    if explorer.inspecting { ProgressView().controlSize(.mini) }
                    Button("Show All", action: showAll).buttonStyle(.link).font(.caption)
                }
                let rows = rank.ordered(explorer.observations)
                if let read = rows.map(\.point.date).max() {
                    // Processes are read less often than the charts.
                    Text(
                        t(
                            "Processes read at %@",
                            read.formatted(.dateTime.hour().minute().second()))
                    )
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                if explorer.awaitsScan {
                    Label("Waiting for the next process reading", systemImage: "hourglass")
                        .font(.caption2).foregroundStyle(.orange)
                }
                ForEach(rows.prefix(6)) { row($0, rank: rank) }
                if rows.isEmpty, !explorer.inspecting, !explorer.awaitsScan {
                    Text("No recent process observations at this time")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(
        _ observation: ExplorerProcessObservation, rank: ExplorerProcessRank
    ) -> some View {
        let isCharted = monitor.contains(observation.id)
        return Button {
            monitor.toggle(observation.id)
            if !isCharted { explorer.showLane("process.\(rank.rawValue)") }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: isCharted ? "checkmark.circle.fill" : "plus.circle")
                    .foregroundStyle(
                        isCharted ? explorer.color(for: observation.id) : .secondary)
                Text(observation.process.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(
                    observation.point.values[rank.metric].map(
                        ExplorerMetrics.processUnit(rank.metric).format) ?? "--"
                )
                .fontWeight(.medium).monospacedDigit()
            }
            .font(.callout).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(monitor.isFull && !isCharted)
        .help(isCharted ? t("Remove from the charts") : t("Chart this process"))
        .accessibilityAddTraits(isCharted ? .isSelected : [])
    }
}

private struct ExplorerValueInspector: View {
    @ObservedObject var explorer: DataExplorerModel
    let monitor: MonitorSelection
    let cursor: ExplorerCursor
    /// Under the charts, where two columns fit.
    let isWide: Bool
    let openMac: (String) -> Void
    let showProcesses: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !explorer.alertEvidence.isEmpty {
                    Text("Alert evidence").font(.subheadline.weight(.semibold))
                    ForEach(explorer.alertEvidence) { alert in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(alert.title).font(.caption.weight(.semibold))
                            Text(alert.body).font(.caption).fixedSize(
                                horizontal: false, vertical: true)
                            Text(
                                alert.evidence?.end ?? alert.date,
                                format: .dateTime.month(.abbreviated).day().hour().minute().second()
                            )
                            .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                }
                let lanes = explorer.lanes.filter { !$0.feed.model.series.isEmpty }
                let selected =
                    lanes.first(where: { $0.id == explorer.selectedLaneID }) ?? lanes.first
                if explorer.isComparing {
                    if isWide {
                        HStack(alignment: .top, spacing: 24) {
                            comparison(selected).frame(maxWidth: .infinity)
                        }
                    } else {
                        comparison(selected)
                    }
                } else {
                    ExplorerCursorValues(
                        explorer: explorer,
                        lanes: lanes,
                        selectedID: selected?.id, revision: explorer.revision, cursor: cursor
                    ) {
                        if let selected {
                            ExplorerTopProcesses(
                                explorer: explorer, monitor: monitor, lane: selected,
                                showAll: showProcesses)
                        }
                    }
                }
                if let lane = selected {
                    Divider()
                    Text(t("%@: visible window", lane.definition.title))
                        .font(.subheadline.weight(.semibold))
                    if lane.feed.model.discrete {
                        Text("State values are not averaged.").font(.caption).foregroundStyle(
                            .secondary)
                        if let note = lane.definition.note {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        TrendStatisticsCaption(model: lane.feed.model)
                        TrendStatisticsSummary(model: lane.feed.model)
                    }
                }
                if let record = explorer.machineRecord {
                    Divider()
                    DisclosureGroup("Recorded machine row") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(record.source).font(.caption.monospaced()).foregroundStyle(
                                .secondary)
                            Text(
                                record.date,
                                format: .dateTime.month(.abbreviated).day().hour().minute().second()
                            )
                            .font(.caption2).foregroundStyle(.secondary)
                            ForEach(record.fields) { field in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(field.name).font(.caption2.monospaced()).foregroundStyle(
                                        .secondary)
                                    Text(field.value ?? t("Not recorded"))
                                        .font(.caption.monospacedDigit()).textSelection(.enabled)
                                }
                            }
                        }.padding(.top, 8)
                    }.font(.caption)
                }
            }.padding(12)
        }
    }
}

extension ExplorerValueInspector {
    @ViewBuilder
    fileprivate func comparison(_ selected: ExplorerLane?) -> some View {
        ExplorerCursorValues(
            explorer: explorer, lanes: [selected].compactMap { $0 }, selectedID: selected?.id,
            revision: explorer.revision, cursor: cursor
        ) { EmptyView() }
        ExplorerBalanceList(explorer: explorer, open: openMac)
    }
}

/// Items in a row that continue on the next line when they run out of width.
private struct Wrapped: Layout {
    let spacing: CGFloat

    private func rows(_ width: CGFloat, _ items: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var line: CGFloat = 0
        var used: CGFloat = 0
        for item in items {
            let size = item.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += line + 2
                line = 0
            }
            points.append(CGPoint(x: x, y: y))
            used = max(used, x + size.width)
            x += size.width + spacing
            line = max(line, size.height)
        }
        return (points, CGSize(width: used, height: y + line))
    }

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
        rows(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        for (item, point) in zip(subviews, rows(bounds.width, subviews).points) {
            item.place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                proposal: .unspecified)
        }
    }
}

/// A chart's values at the shared cursor, or its newest ones. Its own view, so
/// that moving the pointer redraws these and not the charts.
private struct ExplorerLaneValues: View {
    let lane: ExplorerLane
    let showsNames: Bool
    /// Not read. It changes when the readings do.
    let revision: Int
    @ObservedObject var cursor: ExplorerCursor
    /// Called when the pointer enters or leaves the name at a position.
    let highlight: (Int, Bool) -> Void

    var body: some View {
        if showsNames {
            // Chosen by length, not by trying each to see which fits: this is
            // laid out again for every reading of every chart.
            let names = lane.feed.model.series.map(\.name)
            Wrapped(spacing: 12) {
                if names.reduce(0, { $0 + $1.count }) <= 44 {
                    values(names: { $0 })
                } else {
                    values(names: Self.short, distinct: names.count > 3)
                }
            }
        } else {
            values(names: { _ in nil })
        }
    }

    /// A process name without its PID, and no longer than a value needs.
    private static func short(_ name: String) -> String? {
        let name = name.components(separatedBy: " \u{B7} PID ").first ?? name
        // Numbered Macs and helpers differ at the end.
        return name.count > 18 ? name.prefix(8) + "\u{2026}" + name.suffix(8) : name
    }

    private func values(
        names: @escaping (String) -> String?, distinct: Bool = false
    ) -> some View {
        let model = lane.feed.model
        let full = model.series.map(\.name)
        let shown =
            distinct && !lane.definition.isProcess
            ? ExplorerMetrics.distinct(full, except: t("This Mac")) : full
        return ForEach(Array(model.series.enumerated()), id: \.offset) { index, series in
            let reading = DataExplorerModel.reading(series, at: cursor.date, model: model)
            let value = reading.value.map(lane.definition.unit.format)
            HStack(spacing: 5) {
                Circle().fill(series.color).frame(width: 7, height: 7)
                if let name = names(shown[index]) { Text(name).foregroundStyle(.secondary) }
                Text(value ?? "--").monospacedDigit()
            }
            .lineLimit(1).fixedSize()
            .help(series.name)
            .contentShape(Rectangle())
            .onHover { highlight(index, $0) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                series.name.isEmpty ? lane.definition.title : series.name
            )
            .accessibilityValue(value ?? t("Unavailable"))
        }
    }
}

/// Moves the pinned time a sample at a time. Always beside the charts, so its
/// keys work whatever the inspector shows.
private struct ExplorerTimeSteps: View {
    let explorer: DataExplorerModel
    @ObservedObject var cursor: ExplorerCursor

    var body: some View {
        HStack(spacing: 8) {
            step("Previous sample", icon: "backward.end", key: ("[", .command, "⌘[")) {
                explorer.stepCursor(-1)
            }
            step("Next sample", icon: "forward.end", key: ("]", .command, "⌘]")) {
                explorer.stepCursor(1)
            }
            if cursor.pinned {
                step("Unpin time", icon: "pin.slash", key: (.escape, [], "esc")) {
                    explorer.unpinTime()
                }
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    private func step(
        _ title: LocalizedStringKey, icon: String, key: (KeyEquivalent, EventModifiers, String),
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 18, height: 18) }
            .buttonStyle(.plain)
            .keyboardShortcut(key.0, modifiers: key.1)
            .help(Text(title) + Text(verbatim: "  \(key.2)")).accessibilityLabel(title)
    }
}

/// Every chart's value at one moment. The moment is the pointer's, a pinned
/// time, or the newest reading.
private struct ExplorerCursorValues<Cause: View>: View {
    let explorer: DataExplorerModel
    /// Lanes to list. A comparison lists only the chosen chart.
    let lanes: [ExplorerLane]
    let selectedID: String?
    /// Not read. It changes when the readings do, so they are redrawn even if
    /// the cursor has not moved.
    let revision: Int
    @ObservedObject var cursor: ExplorerCursor
    /// What explains the moment, directly under its time.
    @ViewBuilder let cause: Cause

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label(title, systemImage: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(cursor.pinned ? Color.accentColor : .primary)
                Spacer()
            }
            Text(
                cursor.date ?? newest ?? explorer.domain.upperBound,
                format: .dateTime.year().month(.abbreviated).day().hour().minute().second()
            )
            .font(.callout.monospacedDigit()).textSelection(.enabled)
            cause.padding(.vertical, 4)
            // Side by side when the inspector sits under the charts.
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 210), spacing: 8, alignment: .top)],
                alignment: .leading, spacing: 1
            ) { ForEach(lanes) { row($0) } }
            .padding(.horizontal, -6)
        }
    }

    private var title: LocalizedStringKey {
        if cursor.pinned { return "Pinned time" }
        if cursor.date != nil { return "At cursor" }
        return explorer.followsLive ? "Latest" : "End of window"
    }

    private var icon: String {
        if cursor.pinned { return "pin.fill" }
        return cursor.date == nil && explorer.followsLive
            ? "dot.radiowaves.left.and.right" : "scope"
    }

    private var newest: Date? {
        lanes.flatMap { $0.feed.model.series.compactMap(\.column.times.last) }.max()
            .map(Date.init(timeIntervalSinceReferenceDate:))
    }

    private func row(_ lane: ExplorerLane) -> some View {
        let model = lane.feed.model
        let isSelected = lane.id == selectedID
        return Button {
            explorer.selectedLaneID = lane.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                if model.series.count == 1, !explorer.isComparing, !lane.definition.isProcess {
                    line(model.series[0], name: lane.definition.title, lane: lane)
                } else {
                    Text(lane.definition.title).font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(model.series.enumerated()), id: \.offset) { _, series in
                        line(series, name: series.name, lane: lane)
                    }
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.12) : .clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func line(
        _ series: TrendSurfaceSeries, name: String, lane: ExplorerLane
    ) -> some View {
        let reading = DataExplorerModel.reading(series, at: cursor.date, model: lane.feed.model)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(series.color).frame(width: 7, height: 7)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                Text(reading.value.map(lane.definition.unit.format) ?? "--")
                    .fontWeight(.medium).monospacedDigit()
                // Only an average has a range of its own.
                if reading.sourceDuration > 0, let low = reading.minimum,
                    let high = reading.maximum, low != high
                {
                    Text(
                        t(
                            "%1$@ to %2$@", lane.definition.unit.format(low),
                            lane.definition.unit.format(high))
                    )
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                } else if reading.sourceDuration == 0, let observed = reading.observedAt,
                    (cursor.date ?? explorer.domain.upperBound).timeIntervalSince(observed) > 15
                {
                    Text(t("at %@", observed.formatted(.dateTime.hour().minute().second())))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
        .font(.callout)
        .help(
            reading.sourceDuration > 0
                ? t("Average over %@", TrendStatistics.duration(reading.sourceDuration))
                : t("Recorded value"))
    }
}

private struct ExplorerHardwareInspector: View {
    @ObservedObject var hardware: HardwareExplorerModel
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Current inventory, not historical")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack {
                TextField("Filter hardware", text: $query).textFieldStyle(.roundedBorder)
                Button {
                    hardware.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh hardware").disabled(hardware.isRefreshing)
            }
            if let capturedAt = hardware.capturedAt {
                Text(capturedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if hardware.isRefreshing { ProgressView().controlSize(.small) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(
                        hardware.sections.flatMap { $0.root.flattened() }.filter {
                            $0.matches(query)
                        }
                    ) { node in
                        if !node.properties.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(node.title, systemImage: node.systemImage).font(
                                    .callout.weight(.semibold))
                                ForEach(Array(node.properties.enumerated()), id: \.offset) {
                                    _, property in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(property.label).font(.caption2).foregroundStyle(
                                            .secondary)
                                        Text(property.value).font(.caption).textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(12)
        .onAppear { hardware.refreshIfNeeded() }
    }
}

enum ExplorerCSV {
    static func encode(_ charts: [(String, TrendModel)]) -> String {
        var rows = ["Metric,Series,Unit,Timestamp,Value,Minimum,Maximum,SourceSeconds"]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func quoted(_ text: String) -> String {
            let safe =
                ["=", "+", "-", "@", "\t", "\r"].contains(where: { text.hasPrefix($0) })
                ? "'" + text : text
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        for (title, model) in charts {
            for series in model.series {
                let column = series.column
                for index in 0..<column.count {
                    let date = Date(
                        timeIntervalSinceReferenceDate: column.times[
                            column.times.startIndex + index])
                    let duration = column.durations.map { $0[$0.startIndex + index] } ?? 0
                    if let domain = model.xDomain {
                        guard date <= domain.upperBound,
                            date >= domain.lowerBound
                                || date.addingTimeInterval(duration) > domain.lowerBound
                        else { continue }
                    }
                    func number(_ values: ArraySlice<Double>?) -> String {
                        guard let values else { return "" }
                        let value = values[values.startIndex + index] * series.scale
                        return value.isFinite ? String(value) : ""
                    }
                    rows.append(
                        [
                            quoted(title), quoted(series.name), quoted(model.valueUnit ?? ""),
                            formatter.string(from: date),
                            number(column.values), number(column.lows), number(column.highs),
                            String(duration),
                        ].joined(separator: ","))
                }
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }
}

/// How Explorer's lanes share the chart workspace: how many columns, and one
/// height for every lane.
///
/// Lanes split the visible height evenly, between `minimumHeight` (below it
/// the stack scrolls rather than squashing the charts) and `maximumHeight`
/// (so one or two charts on a large display stay a sensible shape). With
/// columns allowed, every column count that fits a lane's minimum width is
/// tried and the one that gives the charts the most area wins; near-ties go to
/// the layout whose charts are closest to a landscape `targetAspect`, so six
/// lanes on a big screen become a 2 x 3 grid rather than six thin strips. If
/// no layout fits without scrolling, the one with the fewest rows does.
/// A focused lane fills the workspace with no cap: focus asks for big.
struct ExplorerLaneLayout: Equatable {
    /// A title, a line of values and a plot about 110 pt high: the shortest
    /// that still shows shape, so a small window holds six charts.
    static let minimumHeight: CGFloat = 170
    static let maximumHeight: CGFloat = 520
    static let minimumColumnWidth: CGFloat = 340
    static let targetAspect: CGFloat = 2.5

    var columns: Int
    var laneHeight: CGFloat

    init(columns: Int, laneHeight: CGFloat) {
        self.columns = columns
        self.laneHeight = laneHeight
    }

    init(
        count: Int, size: CGSize, allowsColumns: Bool, focused: Bool, reserved: CGFloat = 0
    ) {
        let available = max(0, size.height - reserved)
        guard count > 0 else {
            self.init(columns: 1, laneHeight: Self.minimumHeight)
            return
        }
        if focused {
            self.init(columns: 1, laneHeight: max(Self.minimumHeight, available))
            return
        }
        let widest =
            allowsColumns ? max(1, Int(size.width / Self.minimumColumnWidth)) : 1
        var best: (layout: ExplorerLaneLayout, fits: Bool, area: CGFloat, aspect: CGFloat)?
        for columns in 1...min(widest, count) {
            let rows = (count + columns - 1) / columns
            let share = available / CGFloat(rows)
            let height = min(Self.maximumHeight, max(Self.minimumHeight, share))
            let fits = share >= Self.minimumHeight
            let width = size.width / CGFloat(columns)
            let candidate = (
                layout: ExplorerLaneLayout(columns: columns, laneHeight: height), fits: fits,
                area: CGFloat(count) * width * height,
                aspect: abs(log(width / max(1, height) / Self.targetAspect))
            )
            guard let current = best else {
                best = candidate
                continue
            }
            if candidate.fits != current.fits {
                if candidate.fits { best = candidate }
            } else if !candidate.fits {
                // Neither fits: fewer rows means less scrolling.
                best = candidate
            } else if candidate.area > current.area * 1.05 {
                best = candidate
            } else if candidate.area >= current.area * 0.95,
                candidate.aspect < current.aspect
            {
                best = candidate
            }
        }
        self = best?.layout ?? ExplorerLaneLayout(columns: 1, laneHeight: Self.minimumHeight)
    }

    /// Narrowest a column gets in a fixed grid before the grid drops a column.
    static let minimumFixedColumnWidth: CGFloat = 260
    /// Shortest a lane gets in a fixed grid (title, legend and an 80 pt plot).
    static let minimumFixedHeight: CGFloat = 160

    /// The layout for a picked `ExplorerChartLayout`. A fixed grid sizes each
    /// lane so that many fit one screen, whatever the lane count, and the rest
    /// scroll; it uses no more columns than there are lanes or than the width
    /// holds at `minimumFixedColumnWidth`.
    init(
        count: Int, size: CGSize, layout: ExplorerChartLayout, focused: Bool,
        reserved: CGFloat = 0
    ) {
        guard let grid = layout.grid, !focused else {
            self.init(
                count: count, size: size, allowsColumns: layout == .fit, focused: focused,
                reserved: reserved)
            return
        }
        let available = max(0, size.height - reserved)
        let fitting = max(1, Int(size.width / Self.minimumFixedColumnWidth))
        self.init(
            columns: max(1, min(grid.columns, count, fitting)),
            laneHeight: max(Self.minimumFixedHeight, available / CGFloat(grid.rows)))
    }
}

/// The chart layouts Explorer's layout menu offers.
enum ExplorerChartLayout: String, CaseIterable, Identifiable {
    case fit, fitOneColumn, one, two, four, six, nine

    var id: String { rawValue }

    static let fitted: [ExplorerChartLayout] = [.fit, .fitOneColumn]
    static let fixed: [ExplorerChartLayout] = [.one, .two, .four, .six, .nine]

    /// Columns across and rows on one screen, for the fixed grids.
    var grid: (columns: Int, rows: Int)? {
        switch self {
        case .fit, .fitOneColumn: return nil
        case .one: return (1, 1)
        case .two: return (1, 2)
        case .four: return (2, 2)
        case .six: return (3, 2)
        case .nine: return (3, 3)
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .fit: return "Fit to window"
        case .fitOneColumn: return "Fit to window, one column"
        case .one: return "1 per screen"
        case .two: return "2 per screen, stacked"
        case .four: return "4 per screen, 2 × 2"
        case .six: return "6 per screen, 3 × 2"
        case .nine: return "9 per screen, 3 × 3"
        }
    }

    var icon: String {
        switch self {
        case .fit: return "rectangle.expand.vertical"
        case .fitOneColumn: return "rectangle.grid.1x2"
        case .one: return "rectangle"
        case .two: return "rectangle.split.1x2"
        case .four: return "square.grid.2x2"
        case .six: return "rectangle.grid.3x2"
        case .nine: return "square.grid.3x3"
        }
    }
}
