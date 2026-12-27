import MacPerfMonitorCore
import SwiftUI

/// The Hardware tab's first page: this Mac at a glance, drawn rather than
/// listed. A block diagram of the system on a chip (CPU clusters, GPU cores,
/// the Neural Engine, the unified memory they share), capacity bars for
/// memory and volumes, the displays to scale, the battery's health ring, the
/// radios and buses, and the running software. Every card opens its section.
struct HardwareOverviewView: View {
    @ObservedObject var model: HardwareExplorerModel
    /// The alerts' own limit, so this page and a warning never disagree.
    @State private var lowDiskPercent = AlertSettings().config.lowDiskSpaceThresholdPercent

    private var facts: HardwareFacts { model.facts }

    /// Two columns once each fits the widest chip diagram, an Ultra's, on one row.
    static let twoColumnWidth: CGFloat = 930

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= Self.twoColumnWidth
            // One structure for both widths, so the live cards keep their state
            // when the window is resized.
            let columns =
                wide
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    attentionCard
                    columns {
                        macCard
                        socCard
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    HardwarePortsCard(model: model, ports: facts.ports)
                    columns {
                        VStack(spacing: 16) {
                            storageCard
                            connectivityCard
                        }
                        VStack(spacing: 16) {
                            displaysCard
                            // A Mac without a battery has nothing to show here.
                            if facts.battery != nil { batteryCard }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    HardwareSensorsCard(
                        model: model, capturedGroups: facts.sensorGroups,
                        capturedFans: facts.fanRPMs)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { lowDiskPercent = AlertSettings().config.lowDiskSpaceThresholdPercent }
    }

    // MARK: - Needs attention

    @ViewBuilder
    private var attentionCard: some View {
        let items = HardwareAttention.items(
            for: facts, lowDiskPercent: Double(lowDiskPercent))
        if !items.isEmpty {
            VStack(spacing: 8) {
                ForEach(items) { item in
                    HardwareAttentionRow(item: item) { model.selectedID = item.nodeID }
                }
            }
        }
    }

    // MARK: - This Mac

    private var macCard: some View {
        HardwarePanel(
            "This Mac", systemImage: HardwareInventory.macSymbol,
            action: { model.selectedID = "mac" }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text(facts.productName ?? facts.modelIdentifier ?? t("Mac"))
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HardwareFactRows(
                    rows: [
                        ("Model identifier", facts.modelIdentifier),
                        ("macOS", facts.osVersion),
                        (
                            "Last boot",
                            facts.bootTime.map {
                                t(
                                    "%1$@ (up %2$@)",
                                    $0.formatted(date: .abbreviated, time: .shortened),
                                    HardwareUptime.string(since: $0))
                            }
                        ),
                        ("Secure boot", facts.secureBoot),
                    ], hidden: facts.serialNumber.map { ("Serial number", $0) })
            }
        }
    }

    // MARK: - System on a chip

    private var socCard: some View {
        HardwarePanel(
            "System on a chip", systemImage: "cpu", action: { model.selectedID = "processor" }
        ) {
            SoCDiagram(facts: facts) { model.selectedID = $0 }
        }
    }

    // MARK: - Storage

    private var storageCard: some View {
        HardwarePanel(
            "Storage", systemImage: "internaldrive", action: { model.selectedID = "storage" }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                let volumes = facts.overviewVolumes
                if volumes.isEmpty {
                    HardwarePending(isRefreshing: model.isRefreshing)
                } else {
                    ForEach(Array(volumes.enumerated()), id: \.offset) { _, volume in
                        VolumeRow(
                            volume: volume,
                            level: volume.spaceLevel(lowDiskPercent: Double(lowDiskPercent)))
                    }
                }
            }
        }
    }

    // MARK: - Displays

    private var displaysCard: some View {
        HardwarePanel("Displays", systemImage: "display", action: { model.selectedID = "displays" })
        {
            if let displays = facts.displays, !displays.isEmpty {
                HardwareFlowLayout(spacing: 14) {
                    ForEach(Array(displays.enumerated()), id: \.offset) { _, display in
                        DisplayGlyph(display: display)
                    }
                }
            } else {
                HardwarePending(isRefreshing: model.isRefreshing)
            }
        }
    }

    // MARK: - Battery

    private var batteryCard: some View {
        HardwarePanel(
            "Battery", systemImage: "battery.100percent", action: { model.selectedID = "power" }
        ) {
            if let battery = facts.battery {
                HStack(alignment: .center, spacing: 16) {
                    if let health = battery.healthPercent {
                        HealthRing(fraction: health / 100)
                            .frame(width: 72, height: 72)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let health = battery.healthPercent {
                            Text(t("%@%% maximum capacity", "\(Int(health.rounded()))"))
                                .font(.callout.weight(.medium))
                        }
                        HardwareFactRows(rows: [
                            (
                                "Condition",
                                facts.batteryNeedsService.map {
                                    $0 ? t("Service recommended") : t("Normal")
                                } ?? battery.condition
                            ),
                            ("Cycle count", battery.cycleCount.map { "\($0)" }),
                            ("Charge", battery.chargePercent.map { "\(Int($0.rounded()))%" }),
                            (
                                "Capacity",
                                battery.maxCapacitymAh.flatMap { full in
                                    battery.designCapacitymAh.map {
                                        t("%1$@ of %2$@ mAh", "\(full)", "\($0)")
                                    }
                                }
                            ),
                        ])
                    }
                }
            }
        }
    }

    // MARK: - Connectivity

    private var connectivityCard: some View {
        HardwarePanel(
            "Connectivity", systemImage: "antenna.radiowaves.left.and.right",
            action: { model.selectedID = "network" }
        ) {
            HardwareFactRows(rows: [
                (
                    "Wi-Fi",
                    facts.wifiSummary
                        ?? (model.section("wifi") != nil ? t("No Wi-Fi interface") : nil)
                ),
                ("Bluetooth", facts.bluetoothSummary),
                // Where the Ports card lists devices per port, it carries
                // the count; this row is for Macs without port data.
                (
                    "USB devices",
                    facts.ports?.isEmpty == false ? nil : facts.usbDeviceCount.map { "\($0)" }
                ),
                ("Thunderbolt ports", facts.thunderboltPortCount.map { "\($0)" }),
            ])
        }
    }
}

/// "Reading…" while the inventory is being taken, then "Not reported".
private struct HardwarePending: View {
    let isRefreshing: Bool

    var body: some View {
        HStack(spacing: 6) {
            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }
            Text(isRefreshing ? "Reading\u{2026}" : "Not reported")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

/// One thing that needs attention, opening the page that explains it.
private struct HardwareAttentionRow: View {
    let item: HardwareAttention
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        let tint: Color = item.isCritical ? .red : .orange
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
                    .accessibilityLabel(item.isCritical ? Text("Critical") : Text("Warning"))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.callout.weight(.semibold))
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tint.opacity(hovering ? 0.18 : 0.11))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// A volume's name, room left, and a bar that changes colour when it is short.
private struct VolumeRow: View {
    let volume: HardwareFacts.Volume
    let level: HardwareFacts.Volume.SpaceLevel?

    var body: some View {
        let free = volume.usableBytes ?? volume.freeBytes
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(volume.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Group {
                    if let free {
                        Text(
                            t(
                                "%1$@ available of %2$@",
                                ByteFormat.string(free, fractionDigits: 1),
                                ByteFormat.string(volume.capacityBytes, fractionDigits: 0)))
                    } else {
                        Text(ByteFormat.string(volume.capacityBytes, fractionDigits: 0))
                    }
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            if let free {
                let used = volume.capacityBytes - min(free, volume.capacityBytes)
                HardwareCapacityBar(
                    fraction: Double(used) / Double(max(volume.capacityBytes, 1)), tint: tint
                )
                .frame(height: 8)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            level == .critical
                ? Text("Critical") : (level == .low ? Text("Warning") : Text(verbatim: "")))
    }

    private var tint: Color {
        switch level {
        case .critical: return .red
        case .low: return .orange
        case .fine, nil: return .blue
        }
    }
}

// MARK: - Ports

/// What is plugged in, a tile each, then the free ports on one line. A view of
/// its own so the charger's live draw redraws only this card.
private struct HardwarePortsCard: View {
    @ObservedObject var model: HardwareExplorerModel
    let ports: [HardwareFacts.PortSummary]?
    @EnvironmentObject private var sampler: SamplerModel
    @EnvironmentObject private var appState: AppState
    @StateObject private var portPower = PortPowerLiveStore()

    private var isCharging: Bool { ports?.contains(where: \.isCharging) == true }

    var body: some View {
        HardwarePanel(
            "Ports", systemImage: "cable.connector.horizontal",
            action: { model.selectedID = "ports" }
        ) {
            if let ports, !ports.isEmpty {
                let busy = ports.filter { $0.isConnected || !$0.findings.isEmpty }
                let free = ports.filter { !$0.isConnected && $0.findings.isEmpty }
                VStack(alignment: .leading, spacing: 12) {
                    if !busy.isEmpty {
                        HardwareTileGrid(minTileWidth: 210, spacing: 12) {
                            ForEach(busy, id: \.nodeID) { port in
                                PortTile(
                                    port: port,
                                    livePower: port.isCharging
                                        ? portPower.input?.wattsLabel : nil
                                ) {
                                    model.selectedID = port.nodeID
                                }
                            }
                        }
                    }
                    if !free.isEmpty {
                        HardwareFlowLayout(spacing: 6) {
                            Text("Nothing connected:")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 3)
                            ForEach(free, id: \.nodeID) { port in
                                Button(port.title) { model.selectedID = port.nodeID }
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                            }
                        }
                        .font(.callout)
                    }
                    Text(
                        t(
                            "Numbered as macOS reports them, which may not match their order on the "
                                + "case. Plugging something in updates this page.")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } else if ports != nil {
                Text("This Mac's port drivers do not report per-port details.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HardwarePending(isRefreshing: model.isRefreshing)
            }
        }
        .onReceive(sampler.liveTick) {
            guard appState.mainWindowVisible, isCharging else { return }
            portPower.readIfDue()
        }
        .onAppear {
            if isCharging { portPower.readIfDue() }
        }
    }
}

// MARK: - Sensors

/// A view of its own so a sensor sweep redraws only this card.
private struct HardwareSensorsCard: View {
    @ObservedObject var model: HardwareExplorerModel
    /// From the inventory, shown until the first live sweep lands.
    let capturedGroups: [HardwareFacts.SensorGroup]?
    let capturedFans: [Int]?
    @EnvironmentObject private var sampler: SamplerModel
    @EnvironmentObject private var appState: AppState
    @StateObject private var sensorLive = SensorLiveStore()
    @Environment(\.colorScheme) private var colorScheme
    /// The domain whose live per-sensor sheet is open, if any.
    @State private var detailGroup: SensorDetailSelection?
    @State private var columnCount = 4

    /// Every temperature domain as a small chart block in the same
    /// style as the Processes tab's detail rail: a titled `MetricChart` of
    /// the domain's hottest sensor over a fixed five-minute window, live at
    /// the app's refresh cycle while this page is visible. Clicking a block
    /// opens a live sheet listing every individual sensor behind the figure.
    var body: some View {
        let groups = sensorLive.groups.isEmpty ? (capturedGroups ?? []) : sensorLive.groups
        let fans = sensorLive.groups.isEmpty ? (capturedFans ?? []) : sensorLive.fans
        return HardwarePanel(
            "Sensors", systemImage: "thermometer.medium", action: { model.selectedID = "sensors" }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if groups.isEmpty, capturedGroups != nil {
                    Text("No readable temperature sensors on this Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if groups.isEmpty {
                    HardwarePending(isRefreshing: model.isRefreshing)
                } else {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(), spacing: 14, alignment: .top),
                            count: columnCount),
                        alignment: .leading, spacing: 14
                    ) {
                        ForEach(groups, id: \.name) { group in
                            // `group.name` stays the raw English domain name
                            // everywhere else (it is a dictionary key into
                            // `sensorLive.samples` and is matched against the
                            // literals in `sensorSymbol`); only the on-screen
                            // title is translated.
                            SensorChartBlock(
                                title: t(group.name),
                                systemImage: Self.sensorSymbol(group.name),
                                value: TemperatureFormat.string(group.readings.first ?? 0),
                                tint: SensorHeat.color(group.readings.first ?? 0, in: colorScheme),
                                // Plotted in the person's temperature unit; the
                                // heat colour still keys off Celsius.
                                samples: (sensorLive.samples[group.name] ?? []).map {
                                    MetricSample(
                                        date: $0.date, value: TemperatureFormat.display($0.value),
                                        high: $0.high.map(TemperatureFormat.display))
                                },
                                // 60 °C keeps a cool sensor low in the plot;
                                // its Fahrenheit twin (140) would round up to
                                // a 150 top and quarter into 37.5° steps, so
                                // 160 (a 200 top, 50° steps) stands in.
                                minTop: TemperatureFormat.usesFahrenheit ? 160 : 60,
                                quarterSteps: TemperatureFormat.usesFahrenheit,
                                yFormat: { "\(Int(max($0, 0).rounded()))\u{00B0}" },
                                action: { detailGroup = SensorDetailSelection(name: group.name) }
                            )
                        }
                        if !fans.isEmpty {
                            SensorChartBlock(
                                title: t("Fans"),
                                systemImage: "fanblades",
                                value: (fans.max() ?? 0) == 0
                                    ? t("Off") : t("%@ rpm", "\(fans.max() ?? 0)"),
                                tint: (fans.max() ?? 0) == 0 ? .secondary : .teal,
                                samples: sensorLive.samples[SensorLiveStore.fansKey] ?? [],
                                minTop: 2000,
                                yFormat: { "\(Int(max($0, 0).rounded()))" },
                                action: {
                                    detailGroup = SensorDetailSelection(
                                        name: SensorLiveStore.fansKey)
                                }
                            )
                        }
                    }
                    Text(
                        LocalizedStringKey(
                            "Each chart is the hottest sensor of its domain over the last five "
                                + "minutes, live at the refresh cycle. Click a chart to watch "
                                + "every sensor behind it; Details lists the raw keys.")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .onGeometryChange(for: Int.self) {
            max(2, Int($0.size.width / 170))
        } action: {
            columnCount = $0
        }
        .onReceive(sampler.liveTick) {
            guard appState.mainWindowVisible else { return }
            sensorLive.sweepIfDue(floor: detailGroup == nil ? 5 : 2)
        }
        .onAppear {
            sensorLive.seedFromHistory(sampler)
            sensorLive.sweepIfDue()
        }
        .sheet(item: $detailGroup) { selection in
            SensorDetailSheet(store: sensorLive, groupName: selection.name)
        }
    }

    private static func sensorSymbol(_ group: String) -> String {
        switch group {
        case "CPU die (P cores)", "CPU die (E cores)": return "cpu"
        case "GPU clusters": return "square.grid.3x3.fill"
        case "SSD": return "internaldrive"
        case "Battery": return "minus.plus.batteryblock"
        case "Airflow": return "wind"
        case "Wireless": return "wifi"
        case "Voltage rails": return "bolt"
        default: return "thermometer.medium"
        }
    }
}

/// The temperature-to-color ramp for the sensor card figures: cool blue at
/// room temperature through amber to red near the die limit. The ramp is
/// per-appearance: the bright ramp only reads against a dark backdrop, so
/// light mode gets a darker, more saturated variant that stays legible on
/// the grey panel.
private enum SensorHeat {
    static func color(_ celsius: Double, in scheme: ColorScheme) -> Color {
        let t = min(max((celsius - 20) / 80, 0), 1)
        let hue = 0.58 * (1 - t)
        return scheme == .dark
            ? Color(hue: hue, saturation: 0.72, brightness: 0.92)
            : Color(hue: hue, saturation: 0.9, brightness: 0.58)
    }
}

/// Identifies the open per-sensor sheet.
private struct SensorDetailSelection: Identifiable {
    var name: String
    var id: String { name }
}

/// Live channel behind the overview's sensor charts: one queue-confined
/// reader whose first sweep pays discovery and whose repeats re-read only the
/// known keys (tens of milliseconds), throttled so a fast dial cannot turn
/// the full sensor set into a hot loop. Each sweep appends the per-domain
/// hottest (and the fastest fan) to a trailing five-minute trend, and keeps
/// the individual named readings for the detail sheet.
private final class SensorLiveStore: ObservableObject {
    static let fansKey = "Fans"
    static let chartSpan: TimeInterval = 5 * 60

    @Published private(set) var groups: [HardwareFacts.SensorGroup] = []
    @Published private(set) var fans: [Int] = []
    /// Trailing five-minute trend per group name (plus `fansKey`), oldest
    /// first, appended once per sweep.
    @Published private(set) var samples: [String: [MetricSample]] = [:]
    /// Every named reading of the latest sweep, hottest first, per group.
    @Published private(set) var sensorsByGroup: [String: [SensorValue]] = [:]

    private let queue = DispatchQueue(
        label: "uk.co.bzwrd.macperfmonitor.sensor-live", qos: .utility)
    /// Confined to `queue`.
    private let reader = SensorInventoryReader()
    private var lastSweep: Date?
    private var inFlight = false
    private var didSeed = false

    /// Seed every chart from the recorded history so a restart resumes the
    /// trend instead of starting blank. Groups with no persisted column, and a
    /// database that predates them, simply stay empty and fill from the live
    /// sweeps. Safe to call repeatedly; only the first call reads.
    func seedFromHistory(_ model: SamplerModel) {
        guard !didSeed else { return }
        didSeed = true
        model.loadRecentSystemHistory(seconds: Self.chartSpan) { [weak self] points in
            guard let self, !points.isEmpty else { return }
            var seeded: [String: [MetricSample]] = [:]
            for group in HardwareFacts.SensorGroup.displayOrder {
                let series = points.compactMap { point in
                    HardwareFacts.SensorGroup.recordedValue(group, in: point)
                        .map { MetricSample(date: point.date, value: $0) }
                }
                if !series.isEmpty { seeded[group] = series }
            }
            let fanSeries = points.compactMap { point in
                point.fanRPM.map { MetricSample(date: point.date, value: $0) }
            }
            if !fanSeries.isEmpty { seeded[Self.fansKey] = fanSeries }
            guard !seeded.isEmpty else { return }
            // Live sweeps may have landed while the read was in flight; keep
            // any samples newer than the seed rather than dropping them.
            for (key, series) in seeded {
                let seedEnd = series.last?.date ?? .distantPast
                let live = (self.samples[key] ?? []).filter { $0.date > seedEnd }
                self.samples[key] = series + live
            }
        }
    }

    /// `floor` is the minimum interval between SMC sweeps: the card row uses
    /// 5 s, and the open detail sheet tightens it so its rows track closer to
    /// real time.
    func sweepIfDue(now: Date = Date(), floor minInterval: TimeInterval = 5) {
        if let lastSweep, now.timeIntervalSince(lastSweep) < minInterval { return }
        guard !inFlight else { return }
        inFlight = true
        lastSweep = now
        queue.async { [weak self] in
            guard let self else { return }
            let (groups, fans, sensors) = self.reader.read()
            let byGroup = Dictionary(grouping: sensors, by: \.group)
                .mapValues { $0.sorted { $0.celsius > $1.celsius } }
            DispatchQueue.main.async {
                self.inFlight = false
                self.groups = groups
                self.fans = fans
                self.sensorsByGroup = byGroup
                var next = self.samples
                let cutoff = now.addingTimeInterval(-Self.chartSpan - 30)
                for group in groups {
                    guard let hottest = group.readings.first else { continue }
                    var series = next[group.name] ?? []
                    series.append(MetricSample(date: now, value: hottest))
                    series.removeAll { $0.date < cutoff }
                    next[group.name] = series
                }
                if !fans.isEmpty {
                    var series = next[Self.fansKey] ?? []
                    series.append(MetricSample(date: now, value: Double(fans.max() ?? 0)))
                    series.removeAll { $0.date < cutoff }
                    next[Self.fansKey] = series
                }
                self.samples = next
            }
        }
    }
}

/// One domain in the Sensors panel, drawn like the Processes tab's detail
/// rail: a titled `MetricChart` of the hottest sensor over a fixed
/// five-minute window, with the current figure trailing the title. The whole
/// block is a button opening the live per-sensor sheet.
private struct SensorChartBlock: View {
    let title: String
    let systemImage: String
    let value: String
    let tint: Color
    let samples: [MetricSample]
    let minTop: Double
    var quarterSteps = false
    let yFormat: (Double) -> String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Label(title, systemImage: systemImage)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(value)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint)
                }
                MetricChart(
                    samples: samples, tint: tint, minTop: minTop, quarterSteps: quarterSteps,
                    windowSeconds: SensorLiveStore.chartSpan, accessibilityTitle: title,
                    yFormat: yFormat
                )
                .equatable()
                .frame(height: 96)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(t("Watch every %@ sensor live", title))
    }
}

/// The deep-dive modal: every sensor behind one domain figure, re-sorted and
/// re-read live while the sheet is open (the host tightens the sweep floor).
private struct SensorDetailSheet: View {
    @ObservedObject var store: SensorLiveStore
    let groupName: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(t(groupName), systemImage: "thermometer.medium")
                    .font(.headline)
                Spacer()
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            if groupName == SensorLiveStore.fansKey {
                fanRows
            } else {
                sensorRows
            }
        }
        .frame(width: 440, height: 520)
    }

    private var subtitle: String {
        if groupName == SensorLiveStore.fansKey {
            return store.fans.count == 1
                ? t("1 fan, live") : t("%@ fans, live", "\(store.fans.count)")
        }
        let count = store.sensorsByGroup[groupName]?.count ?? 0
        return count == 1 ? t("1 sensor, live") : t("%@ sensors, live", "\(count)")
    }

    private var sensorRows: some View {
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                ForEach(store.sensorsByGroup[groupName] ?? []) { sensor in
                    GridRow {
                        Text(sensor.key)
                            .font(.callout.monospaced())
                            .gridColumnAlignment(.leading)
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary.opacity(0.5))
                                Capsule()
                                    .fill(SensorHeat.color(sensor.celsius, in: colorScheme))
                                    .frame(
                                        width: proxy.size.width
                                            * min(max((sensor.celsius - 20) / 90, 0.02), 1))
                            }
                        }
                        .frame(height: 7)
                        .gridCellUnsizedAxes(.vertical)
                        Text(TemperatureFormat.string(sensor.celsius, fractionDigits: 1))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(SensorHeat.color(sensor.celsius, in: colorScheme))
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .padding(16)
        }
    }

    private var fanRows: some View {
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                ForEach(Array(store.fans.enumerated()), id: \.offset) { index, rpm in
                    GridRow {
                        Text(t("Fan %@", "\(index + 1)"))
                            .font(.callout)
                            .gridColumnAlignment(.leading)
                        Text(rpm == 0 ? t("Off") : t("%@ rpm", "\(rpm)"))
                            .font(.callout.monospacedDigit())
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .padding(16)
        }
    }
}

/// The charger's live draw for the Ports card: one small IOKit read,
/// throttled so a fast refresh cycle cannot turn it into a hot loop.
private final class PortPowerLiveStore: ObservableObject {
    @Published private(set) var input: PowerInput?
    private var lastRead: Date?
    private var inFlight = false

    func readIfDue(now: Date = Date(), every interval: TimeInterval = 2) {
        if let lastRead, now.timeIntervalSince(lastRead) < interval { return }
        guard !inFlight else { return }
        inFlight = true
        lastRead = now
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let input = PortRegistryReader.powerInput()
            DispatchQueue.main.async {
                self?.inFlight = false
                self?.input = input
            }
        }
    }
}

/// One port on the overview, opening the port's page.
private struct PortTile: View {
    let port: HardwareFacts.PortSummary
    /// "7.1 W" on the port the Mac is charging through.
    let livePower: String?
    let open: () -> Void
    @State private var hovering = false

    private var hasWarning: Bool { port.findings.contains { $0.severity == .warning } }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: port.systemImage)
                        .font(.title3)
                        .foregroundStyle(port.isConnected ? Color.accentColor : Color.secondary)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(port.title)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text(port.headline)
                            .font(.caption)
                            .foregroundStyle(port.isConnected ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if port.isCharging {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("Charging")
                            .help("Charging through this port")
                    }
                }
                ForEach(Array(port.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let livePower {
                    Text(t("Drawing %@ now", livePower))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
                }
                ForEach(port.findings) { finding in
                    Label(
                        finding.title,
                        systemImage: finding.severity == .warning
                            ? "exclamationmark.triangle.fill" : "info.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(finding.severity == .warning ? .orange : .blue)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.08 : 0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        hasWarning ? Color.orange.opacity(0.6) : Color.primary.opacity(0.12),
                        lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Label/value rows for a card, skipping facts that are not known yet.
private struct HardwareFactRows: View {
    // The label half of each row is always a literal at the call site (a
    // LocalizedStringKey), so it re-resolves against the translation table
    // itself; the value half is the device's own data (a String) and is
    // rendered verbatim.
    let rows: [(LocalizedStringKey, String?)]
    /// A row whose value stays covered until clicked, so it is not shared in a
    /// screenshot by accident.
    var hidden: (LocalizedStringKey, String)? = nil
    @State private var isRevealed = false

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if let value = row.1 {
                    GridRow {
                        Text(row.0)
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.leading)
                        Text(value)
                            .textSelection(.enabled)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let hidden {
                GridRow {
                    Text(hidden.0)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if isRevealed { Text(hidden.1).textSelection(.enabled) }
                        HardwareRevealButton(what: Text(hidden.0), isRevealed: $isRevealed)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.callout)
    }
}

enum HardwareUptime {
    static func string(since boot: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(boot))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days)d") }
        if hours > 0 || days > 0 { parts.append("\(hours)h") }
        parts.append("\(minutes)m")
        return parts.joined(separator: " ")
    }
}

// MARK: - Drawings

/// The system on a chip as blocks: CPU clusters with one square per core,
/// the GPU's cores, the Neural Engine, and the unified memory underneath.
private struct SoCDiagram: View {
    let facts: HardwareFacts
    /// Opens a section: the memory under the chip has one of its own.
    let open: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let chip = facts.chipName {
                Text(chip)
                    .font(.title3.weight(.semibold))
            }
            HardwareFlowLayout(spacing: 8, equalHeights: true) {
                cpuBlock
                gpuBlock
                aneBlock
            }
            Button {
                open("memory")
            } label: {
                memoryBlock
            }
            .buttonStyle(.plain)
        }
    }

    private var cpuBlock: some View {
        SoCBlock(title: "CPU", subtitle: cpuSubtitle) {
            VStack(alignment: .leading, spacing: 8) {
                if let p = facts.performanceCores {
                    CoreGrid(count: p, color: .orange, label: t("%@ performance", "\(p)"))
                }
                if let e = facts.efficiencyCores {
                    CoreGrid(count: e, color: .teal, label: t("%@ efficiency", "\(e)"))
                }
                if facts.performanceCores == nil, facts.efficiencyCores == nil {
                    Text("Reading\u{2026}").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var cpuSubtitle: String {
        let total = (facts.performanceCores ?? 0) + (facts.efficiencyCores ?? 0)
        guard total > 0 else { return "" }
        return total == 1 ? t("1 core") : t("%@ cores", "\(total)")
    }

    private var gpuBlock: some View {
        SoCBlock(title: "GPU", subtitle: coreCountSubtitle(facts.gpuCores)) {
            if let cores = facts.gpuCores {
                // Seven across: 14-core and 28-core parts fill their rows.
                CoreGrid(
                    count: cores, color: .green, label: facts.metalSupport ?? "Metal", )
            } else {
                Text("Reading\u{2026}").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// "1 core" / "%@ cores", or empty while the count is still unknown.
    private func coreCountSubtitle(_ count: Int?) -> String {
        guard let count else { return "" }
        return count == 1 ? t("1 core") : t("%@ cores", "\(count)")
    }

    private var aneBlock: some View {
        SoCBlock(
            title: "Neural Engine", subtitle: coreCountSubtitle(facts.neuralEngineCores)
        ) {
            VStack(spacing: 6) {
                Image(systemName: "brain")
                    .font(.system(size: 22))
                    .foregroundStyle(.pink)
                if let cores = facts.neuralEngineCores {
                    CoreGrid(count: cores, color: .pink, label: nil, maxPerRow: 8, size: 7)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var memoryBlock: some View {
        HStack {
            Image(systemName: "memorychip")
                .foregroundStyle(.purple)
            Text("Unified memory")
                .font(.callout.weight(.medium))
            Spacer()
            Text(memoryText)
                .font(.callout)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.purple.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.purple.opacity(0.35), lineWidth: 1))
    }

    private var memoryText: String {
        var parts: [String] = []
        if let bytes = facts.memoryBytes {
            parts.append(ByteFormat.string(bytes, fractionDigits: 0))
        }
        if let type = facts.memoryType { parts.append(type) }
        return parts.isEmpty ? t("Reading\u{2026}") : parts.joined(separator: ", ")
    }
}

private struct SoCBlock<Content: View>: View {
    // Always a literal at the call site; subtitle stays String because it is
    // built at runtime (a translated "%@ cores" or similar).
    let title: LocalizedStringKey
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(8)
        .frame(minWidth: 100, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}

/// One square per core, wrapped into rows.
private struct CoreGrid: View {
    let count: Int
    let color: Color
    let label: String?
    /// The widest a row gets; the grid then balances its rows, so 14 cores
    /// draw as 7 + 7, 24 as 8 + 8 + 8, and an 80-core GPU as 8 rows of 10.
    var maxPerRow: Int = 10
    var size: CGFloat = 12

    private var rows: Int { max(1, (count + maxPerRow - 1) / maxPerRow) }
    private var columns: Int { max(1, (count + rows - 1) / rows) }
    /// Smaller squares past 40 cores keep the biggest chips compact.
    private var side: CGFloat { count > 40 ? size * 0.8 : size }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        if index < count {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(color.opacity(0.85))
                                .frame(width: side, height: side)
                        }
                    }
                }
            }
            if let label {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct HardwareCapacityBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(tint.opacity(0.8))
                    .frame(width: max(0, min(1, fraction)) * proxy.size.width)
            }
        }
    }
}

private struct HealthRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 9)
            Circle()
                .trim(from: 0, to: max(0, min(1, fraction)))
                .stroke(color, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int((fraction * 100).rounded()))%")
                .font(.callout.weight(.semibold).monospacedDigit())
        }
    }

    private var color: Color {
        if fraction >= 0.8 { return .green }
        if fraction >= 0.6 { return .orange }
        return .red
    }
}

/// A display drawn to its aspect ratio, with its name and resolution beside it.
private struct DisplayGlyph: View {
    let display: HardwareFacts.Display

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.3), lineWidth: 1.5)
                )
                .frame(width: 110, height: 110 * aspect)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(display.name)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if display.pixelWidth > 0 {
                    // Verbatim: a resolution takes no thousands separators.
                    Text(t("%@ pixels", "\(display.pixelWidth) x \(display.pixelHeight)"))
                }
                if let resolution = display.shortResolution {
                    Text(t("Looks like %@", resolution))
                }
                Text(
                    [
                        display.isBuiltIn ? t("Built-in") : t("External"),
                        display.isMain ? t("Main display") : nil,
                    ].compactMap { $0 }.joined(separator: ", "))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(width: 330, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var aspect: CGFloat {
        guard display.pixelWidth > 0, display.pixelHeight > 0 else { return 0.625 }
        return CGFloat(display.pixelHeight) / CGFloat(display.pixelWidth)
    }
}
