import MacPerfMonitorCore
import SwiftUI

/// How a metric's values read on the detail chart's Y axis and in read-outs:
/// as a byte size or rate, or as a 0...100 percentage/index.
enum MetricUnit {
    case bytes
    /// Bytes per second, read as "85.5 MB/s".
    case byteRate
    case percent
    case watts
    case celsius
    case rpm
    case minutes
    case count
    case millisecondsPerSecond

    func format(_ value: Double) -> String {
        switch self {
        case .bytes: return ByteFormat.string(UInt64(max(0, value.rounded())))
        case .byteRate: return ByteFormat.rate(max(0, value))
        case .percent: return "\(Int(value.rounded()))%"
        case .watts: return String(format: "%.2f W", value)
        case .celsius: return TemperatureFormat.string(value)
        case .rpm: return "\(Int(max(0, value.rounded()))) rpm"
        case .minutes:
            guard value.isFinite, value >= 0, value < Double(Int.max) else {
                return t("Not reported")
            }
            if value < 1 { return t("0 min") }
            return BatteryFormat.duration(minutes: Int(value.rounded(.down)))
        case .count:
            guard value.isFinite, value >= 0 else { return t("Not reported") }
            return value.formatted(.number.precision(.fractionLength(0)))
        case .millisecondsPerSecond:
            guard value.isFinite, value >= 0 else { return t("Unavailable") }
            return t("%@ ms/s", value.formatted(.number.precision(.fractionLength(0...1))))
        }
    }

    /// A value as an axis chart plots it. Temperatures are plotted in the
    /// person's unit so the gridlines land on round numbers there; `format`
    /// still takes Celsius, for the card's own readouts.
    func plotted(_ value: Double) -> Double {
        self == .celsius ? TemperatureFormat.display(value) : value
    }

    /// The label for a value already passed through `plotted`.
    func axisFormat(_ plottedValue: Double) -> String {
        self == .celsius ? TemperatureFormat.label(plottedValue) : format(plottedValue)
    }
}

/// The plain-language explanation shown in a metric's detail modal: what the
/// figure means, and exactly how MacPerfMonitor calculates it.
struct MetricExplanation {
    let meaning: LocalizedStringKey
    let calculation: LocalizedStringKey
}

/// One memory figure rendered as a card: a label, the current value, and a
/// trend sparkline. Clicking a card opens a detail modal with a larger, axed
/// chart and the explanation. This single design is shared by the Dashboard
/// headline row and the Processes-tab header, so the same figures are presented
/// the same way on both screens.
struct MetricCardData: Identifiable {
    let label: String
    var value: String?
    var tint: Color = .primary
    /// Timestamped trend at full resolution: the sparkline and the detail
    /// sheet's chart reduce it at draw time (docs/chart-rules.md, rule 1).
    var samples: [MetricSample] = []
    /// Secondary series drawn behind the main one on the detail sheet, each
    /// with a legend label (the 5 and 15 minute load averages).
    var companions: [MetricCompanionSamples] = []
    /// Legend label for the main series when companions are shown ("1 min").
    var seriesLabel: String? = nil
    /// The raw window column behind a live card's sparkline (zero-copy), for
    /// `MetricCardFeed`; `samples` is left empty for those cards.
    var column: LiveColumn? = nil
    /// A point-in-time gauge shown instead of a sparkline, for metrics that are a
    /// *state* rather than a trend (e.g. battery wear, which barely moves over the
    /// window so a line would read as flat/broken). Takes precedence over
    /// `samples` in the card's graph area.
    var gauge: MetricGauge? = nil
    /// How the values read on the detail chart's axis.
    var unit: MetricUnit = .bytes
    /// Fixed vertical scale for live card and detail charts.
    var yDomain: ClosedRange<Double>? = nil
    /// Optional small secondary text shown just after the value (for example a
    /// reference total beside the free figure). Rendered in a quieter style so
    /// it does not compete with the headline value.
    var detail: String? = nil
    /// Short hover tooltip; the richer story lives in `explanation`.
    var help: String? = nil
    /// Long-form explanation shown in the detail modal opened on click.
    var explanation: MetricExplanation? = nil
    /// When set, the headline value and the sparkline are AppKit views that
    /// repaint from this feed on every tick; the rest of the card is static.
    /// `value`, `samples` and `yDomain` then only seed the detail sheet.
    var live: MetricCardFeed? = nil
    var statisticsModel: TrendModel? = nil
    var timeDomain: ClosedRange<Date>? = nil
    var context: String? = nil
    var expandedLabels = false

    var id: String { label }

    /// `label` and `help` are stored as `String` because `label` also serves as
    /// `id`; these expose them as keys for the views that display them.
    var labelKey: LocalizedStringKey { LocalizedStringKey(label) }
    var helpKey: LocalizedStringKey? { help.map { LocalizedStringKey($0) } }

    /// The card's data with the feed's current figures, for the detail sheet.
    var snapshot: MetricCardData {
        guard let live else { return self }
        var copy = self
        copy.value = live.value
        copy.samples = live.samples
        copy.companions = live.companionSamples
        copy.yDomain = live.yDomain
        copy.tint = Color(nsColor: live.tint)
        if live.trend.model.statisticsInterval != nil {
            var model = live.trend.model
            model.bare = false
            model.showsTimeAxis = true
            model.plotBorder = true
            model.leftGutter = 60
            copy.statisticsModel = model
        }
        copy.live = nil
        return copy
    }
}

/// A labelled secondary series for a metric detail sheet.
struct MetricCompanionSamples {
    var label: String
    /// Opacity of the line relative to the main series' tint.
    var alpha: CGFloat
    var samples: [MetricSample]
}

/// A point-in-time gauge for a state metric: a horizontal bar filled to
/// `fraction` (0...1), with an optional tick marking a meaningful threshold (e.g.
/// battery's 80% service line). Shown in a card's graph area in place of a
/// sparkline.
struct MetricGauge: Equatable {
    var fraction: Double
    var threshold: Double? = nil
}

/// A single metric card. The fixed-height graph area keeps every card the same
/// height so a row or grid stays tidy. The whole card is a button that opens a
/// detail modal explaining the figure and showing its chart in full.
struct MetricCard: View {
    /// Height of the chart strip inside a compact card, and so of the card
    /// itself, since these are sized by their content. Roughly a quarter taller
    /// than it was: the strips are the part being read, and at the old height a
    /// trend had almost no room to be one.
    static let stripHeight: CGFloat = 57

    /// Narrowest a card is laid out at in a row before the row wraps to a grid.
    static let minimumWidth: CGFloat = 150

    let data: MetricCardData
    /// Fixed viewport shared by every card in the owning live page.
    var xDomain: ClosedRange<Date>? = nil
    /// When true, the graph area shows a spinner in place of the sparkline while
    /// the page's range data reloads. Gauges (live state) are left as-is.
    var loading: Bool = false
    var onOpen: (() -> Void)? = nil

    private struct DetailSnapshot: Identifiable {
        let id = UUID()
        let data: MetricCardData
        let xDomain: ClosedRange<Date>?
    }

    @State private var detailSnapshot: DetailSnapshot?
    @State private var hovering = false

    var body: some View {
        Button(action: openDetails) {
            cardBody
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(data.helpKey ?? "")
        .modifier(SpokenCardValue(data: data))
        .accessibilityHint(
            data.explanation != nil ? "Opens an explanation of this figure." : ""
        )
        .sheet(item: $detailSnapshot) { snapshot in
            MetricDetailSheet(data: snapshot.data, xDomain: snapshot.xDomain)
        }
    }

    private func openDetails() {
        if let onOpen {
            onOpen()
            return
        }
        guard data.explanation != nil, !loading else { return }
        detailSnapshot = DetailSnapshot(
            data: data.snapshot, xDomain: data.timeDomain ?? data.live?.xDomain ?? xDomain)
    }

    private var cardChart: TrendModel? {
        guard var model = data.statisticsModel else { return nil }
        model.bare = true
        model.showsTimeAxis = false
        model.plotBorder = false
        return model
    }

    private var valueLayout: AnyLayout {
        data.expandedLabels
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 4))
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Label row: a small tint dot acts as a series marker, the label is a
            // quiet uppercase caption, and the info glyph (only when there is an
            // explanation to open) sits at the trailing edge.
            HStack(spacing: 5) {
                Circle()
                    .fill(data.tint)
                    .frame(width: 6, height: 6)
                Text(LocalizedStringKey(data.label))
                    .textCase(.uppercase)
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                    .lineLimit(data.expandedLabels ? 2 : 1, reservesSpace: data.expandedLabels)
                    .minimumScaleFactor(data.expandedLabels ? 0.8 : 1)
                Spacer(minLength: 4)
                if data.explanation != nil {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            // The number does the talking: a precise, neutral, monospaced value
            // rather than a loud colour. Any reference detail trails quietly.
            valueLayout {
                if let live = data.live {
                    LiveValueLabel(feed: live)
                } else {
                    Text(data.value ?? "—")
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if data.detail != nil || data.expandedLabels {
                    Text(data.detail ?? " ")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityHidden(data.detail == nil)
                }
            }
            Group {
                if let gauge = data.gauge {
                    MetricGaugeBar(
                        fraction: gauge.fraction, threshold: gauge.threshold, tint: data.tint)
                } else if let live = data.live {
                    ScaledSparkline(feed: live, onActivate: openDetails)
                } else if loading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else if let chart = cardChart {
                    TrendSnapshotChart(model: chart, onActivate: openDetails)
                } else if data.samples.count >= 2 {
                    StaticCardStrip(
                        data: data, xDomain: data.timeDomain ?? xDomain, onActivate: openDetails)
                } else {
                    Color.clear
                }
            }
            .frame(height: MetricCard.stripHeight)
            .accessibilityHidden(true)
            if let context = data.context {
                Text(context)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        // Fill the row's height so cards of differing content (e.g. beside the
        // Processes-tab core grid) come out the same height; in an equal-height row
        // like the Dashboard's this is a no-op.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.vertical, 11)
        .padding(.horizontal, 13)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.quaternary.opacity(hovering ? 0.5 : 0.32))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    hovering ? data.tint.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: hovering ? 1 : 0.5
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// What VoiceOver says for a card. A live card's figure changes without SwiftUI
/// knowing, so the label follows its feed, but only while VoiceOver is on.
private struct SpokenCardValue: ViewModifier {
    let data: MetricCardData
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var live: String?

    func body(content: Content) -> some View {
        let value = data.live == nil ? data.value : live ?? data.live?.value ?? data.value
        content
            .accessibilityLabel(
                "\(t(data.label)): \(value ?? t("Unavailable"))"
                    + (data.detail.map { ", \($0)" } ?? "")
            )
            .task(id: voiceOver) {
                guard voiceOver, let feed = data.live else { return }
                while !Task.isCancelled {
                    if live != feed.value { live = feed.value }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

/// A card sparkline with the least scale it can get away with: a hairline at the
/// bottom to sit the trend on, and the window's peak in the top corner.
///
/// The strip is drawn bare, with no axes, which is right for something this
/// small but left it impossible to read a height against. These two marks are
/// what the charts in the detail rail get from a full axis, at a fraction of the
/// ink.
/// The strip of a card whose data arrives as samples rather than a live feed
/// (the Battery tab's cards): the same bare strip, peak label and baseline the
/// live cards draw, fed from the samples whenever they change, so every card
/// in the app follows the chart rules.
private struct StaticCardStrip: View {
    let data: MetricCardData
    var xDomain: ClosedRange<Date>?
    var onActivate: (() -> Void)?
    @State private var feed = MetricCardFeed()

    /// What a republish depends on. The samples are append-only or reloaded
    /// whole, so the count and the end points identify them without an O(n)
    /// comparison on every render.
    private struct Key: Equatable {
        var count: Int
        var first: Date?
        var last: Date?
        var upper: Date?
        var tint: Color
    }

    private var key: Key {
        Key(
            count: data.samples.count, first: data.samples.first?.date,
            last: data.samples.last?.date, upper: xDomain?.upperBound, tint: data.tint)
    }

    var body: some View {
        ScaledSparkline(feed: feed, scrubbable: true, onActivate: onActivate)
            .onAppear(perform: publish)
            .onChange(of: key) { _ in publish() }
    }

    private func publish() {
        let column = LiveColumn(
            data.samples.map { TrendPoint(date: $0.date, value: $0.value, high: $0.high) })
        let peak = column.range.map { t("peak %@", data.unit.format($0.max)) }
        feed.publish(
            value: data.value, tint: NSColor(data.tint), column: column, xDomain: xDomain,
            yDomain: data.yDomain, peak: peak, name: t(data.label), format: data.unit.format)
    }
}

private struct ScaledSparkline: View {
    let feed: MetricCardFeed
    var scrubbable = false
    var onActivate: (() -> Void)?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            LiveSparkline(
                feed: feed, lineWidth: 1.5, scrubbable: scrubbable, onActivate: onActivate)
            VStack(alignment: .trailing, spacing: 0) {
                LiveText(
                    feed: feed.peakText, font: .systemFont(ofSize: 9),
                    color: .tertiaryLabelColor, alignment: .right
                )
                .padding(.trailing, 1)
                Spacer(minLength: 0)
                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(maxWidth: .infinity)
                    .frame(height: 0.5)
            }
            .allowsHitTesting(false)
        }
    }
}

/// The bar drawn for a `MetricGauge`: a quiet track, a tinted fill to the
/// fraction, and a thin tick at the threshold so "where am I on the scale" and
/// "how close to the limit" both read at a glance — appropriate for a value that
/// is a state, not a trend.
private struct MetricGaugeBar: View {
    let fraction: Double
    let threshold: Double?
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let f = min(1, max(0, fraction))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18)).frame(height: 7)
                Capsule().fill(tint).frame(width: max(3, w * f), height: 7)
                if let threshold {
                    Rectangle()
                        .fill(Color.primary.opacity(0.45))
                        .frame(width: 1.5, height: 13)
                        .offset(x: w * min(1, max(0, threshold)) - 0.75)
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

/// The standard memory cards laid out responsively: a single row when there is
/// room, otherwise a wrapping grid. An optional slim header above the row names
/// the group and reports total installed RAM — the denominator for the whole
/// breakdown — in one stable place, so no individual card has to carry it. Used
/// verbatim by the Dashboard and the Processes header so the two screens match.
struct MetricCardsRow: View {
    let cards: [MetricCardData]
    /// Fixed live viewport used by every timestamped card in the row.
    var xDomain: ClosedRange<Date>? = nil
    /// Total installed RAM; when set, shown in the header as "X installed".
    var totalRAM: UInt64? = nil
    var gridColumns: Int = 3
    /// Forwarded to each card: shows a spinner in the graph area while the page's
    /// range data reloads.
    var loading: Bool = false
    var onSelect: ((MetricCardData) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let totalRAM {
                HStack(spacing: 6) {
                    Text("MEMORY")
                        .font(.caption2.weight(.semibold))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("\(ByteFormat.string(totalRAM)) installed")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(ByteFormat.string(totalRAM)) installed RAM")
                }
            }
            cardsLayout
        }
    }

    /// The row's available width, read from the layout pass. It decides between
    /// one row and a wrapped grid. This replaced `ViewThatFits` over an HStack
    /// and a `LazyVGrid`: that measured BOTH candidates (and rebuilt the lazy
    /// grid's items) on every update, which at a 4 Hz live refresh was the
    /// single largest main-thread cost on the Dashboard.
    @State private var availableWidth: CGFloat = 0

    private static let spacing: CGFloat = 12

    private var fitsOnOneRow: Bool {
        guard availableWidth > 0, cards.count > 1 else { return true }
        let needed =
            CGFloat(cards.count) * MetricCard.minimumWidth
            + CGFloat(cards.count - 1) * Self.spacing
        return availableWidth >= needed
    }

    /// Cards chunked into grid rows of `gridColumns`, padded so every row has
    /// the same number of cells and the cells stay equal width.
    private var gridRows: [[MetricCardData?]] {
        let columns = max(1, gridColumns)
        return stride(from: 0, to: cards.count, by: columns).map { start in
            var row: [MetricCardData?] = Array(cards[start..<min(start + columns, cards.count)])
            while row.count < columns { row.append(nil) }
            return row
        }
    }

    private var cardsLayout: some View {
        Group {
            if fitsOnOneRow {
                HStack(alignment: .top, spacing: Self.spacing) {
                    ForEach(cards) { card in
                        MetricCard(
                            data: card, xDomain: xDomain, loading: loading,
                            onOpen: onSelect.map { select in { select(card) } })
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    ForEach(Array(gridRows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: Self.spacing) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, card in
                                if let card {
                                    MetricCard(
                                        data: card, xDomain: xDomain, loading: loading,
                                        onOpen: onSelect.map { select in { select(card) } })
                                } else {
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            availableWidth = $0
        }
        // Size the row to the tallest card's NATURAL height, not the space offered.
        // The cards fill height to match each other (so a mixed row like the
        // Processes header lines up), but the row itself never grows past that —
        // without this the maxHeight-filling cards make the row greedy.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Overlays a small spinner over a chart (dimming the chart) while its range
/// data reloads, so a range change shows progress instead of appearing to hang.
/// Shared by the Dashboard and Energy timelines. Only flips when the page marks
/// itself as awaiting a new range, so the silent periodic refresh never trips it.
extension View {
    func chartReloading(_ isLoading: Bool) -> some View {
        self
            .opacity(isLoading ? 0.3 : 1)
            .overlay { if isLoading { ProgressView().controlSize(.small) } }
            .animation(.easeInOut(duration: 0.15), value: isLoading)
    }
}

/// The modal shown when a metric card is clicked: the figure, a larger chart
/// with time and value axes, and a plain-language explanation of what the
/// figure means and how MacPerfMonitor calculates it.
struct MetricDetailSheet: View {
    let data: MetricCardData
    var xDomain: ClosedRange<Date>? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let model = data.statisticsModel {
                        Text("Snapshot, not live")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let domain = model.xDomain {
                            Text(
                                TrendStatistics.intervalText(
                                    start: domain.lowerBound.timeIntervalSinceReferenceDate,
                                    end: domain.upperBound.timeIntervalSinceReferenceDate)
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                        TrendSnapshotChart(model: model).frame(height: 300)
                        TrendStatisticsCaption(model: model)
                        Text("Selected-range statistics").font(.headline)
                        TrendStatisticsSummary(model: model)
                    } else {
                        MetricDetailChart(
                            samples: data.samples, companions: data.companions,
                            seriesLabel: data.seriesLabel, tint: data.tint, unit: data.unit,
                            xDomain: xDomain, yDomain: data.yDomain
                        )
                        .frame(height: data.companions.isEmpty ? 300 : 324)
                    }
                    if let explanation = data.explanation {
                        explanationSection("What it means", explanation.meaning)
                        explanationSection("How it's calculated", explanation.calculation)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(
            width: 760,
            height: min(780, max(480, (NSScreen.main?.visibleFrame.height ?? 900) - 120)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(data.tint)
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(data.label))
                    .font(.title2.weight(.semibold))
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(data.value ?? "—")
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(data.tint)
                    if let detail = data.detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
    }

    private func explanationSection(
        _ title: LocalizedStringKey, _ body: LocalizedStringKey
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(body)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The detail sheet's chart: the same drawing as every other chart in the app
/// (a smoothed mean inside a band of the extremes, gaps left open, a monotone
/// curve), with visible time and value axes, a framed plot, and a hover
/// read-out. Companion series draw behind the main one in fainter shades of
/// its tint, with a legend beneath. The Y axis is formatted in the metric's
/// own units and fits the readings where the metric has no natural scale.
struct MetricDetailChart: View {
    let samples: [MetricSample]
    var companions: [MetricCompanionSamples] = []
    var seriesLabel: String? = nil
    var tint: Color
    var unit: MetricUnit
    var xDomain: ClosedRange<Date>? = nil
    var yDomain: ClosedRange<Double>? = nil

    var body: some View {
        if samples.count < 2 {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 8) {
                chart
                if !companions.isEmpty { legend }
            }
        }
    }

    private var chart: some View {
        let domain = yDomain ?? fittedDomain
        return TrendChart(
            series: series,
            xDomain: xDomain,
            yDomain: unit.plotted(domain.lowerBound)...unit.plotted(domain.upperBound),
            yFormat: unit.axisFormat,
            showsTimeAxis: true,
            plotBorder: true,
            scrubbable: true,
            leftGutter: 56
        )
        .accessibilityLabel("Trend chart")
    }

    /// Companions first, so the main line is drawn over them.
    private var series: [TrendSeries] {
        var out = companions.map { companion in
            TrendSeries(
                points: Self.points(companion.samples, unit: unit),
                color: tint.opacity(companion.alpha), lineWidth: 1.4)
        }
        out.append(
            TrendSeries(
                points: Self.points(samples, unit: unit), color: tint, reduction: reduction))
        return out
    }

    /// Temperatures and fan speeds follow the maximum; everything else the mean
    /// (docs/chart-rules.md, rule 2).
    private var reduction: TrendSurfaceSeries.Reduction {
        switch unit {
        case .celsius, .rpm: return .maximum
        case .percent, .bytes, .byteRate, .watts, .minutes, .count, .millisecondsPerSecond:
            return .mean
        }
    }

    private static func points(_ samples: [MetricSample], unit: MetricUnit) -> [TrendPoint] {
        samples.map {
            TrendPoint(
                date: $0.date, value: unit.plotted($0.value), high: $0.high.map(unit.plotted))
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            legendEntry(seriesLabel ?? "", opacity: 1)
            ForEach(Array(companions.enumerated()), id: \.offset) { _, companion in
                legendEntry(companion.label, opacity: companion.alpha)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.leading, 56)
    }

    private func legendEntry(_ label: String, opacity: CGFloat) -> some View {
        HStack(spacing: 5) {
            Capsule()
                .fill(tint.opacity(opacity))
                .frame(width: 14, height: 3)
            Text(LocalizedStringKey(label))
        }
    }

    private var emptyState: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(.quaternary.opacity(0.3))
            .overlay(
                Text("Building history\u{2026}")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            )
    }

    /// Y domain when the card has none of its own. A percentage keeps its true
    /// 0 to 100 scale so the danger bands stay meaningful; a byte, power or
    /// fan figure runs from zero to a rounded peak with a little headroom; a
    /// temperature fits the readings with a floor on its span, so a sensor
    /// sitting between 60 and 90 degrees is not a flat ribbon through the
    /// middle of a 0 to 110 axis (rule 5).
    private var fittedDomain: ClosedRange<Double> {
        let values = samples.map(\.value) + companions.flatMap { $0.samples.map(\.value) }
        let peak = values.max() ?? 0
        switch unit {
        case .percent: return 0...100
        case .bytes: return 0...LiveChartGeometry.niceCeiling(max(peak * 1.12, 1))
        case .byteRate: return 0...LiveChartGeometry.binaryNiceCeiling(max(peak * 1.12, 1))
        case .watts, .rpm, .minutes, .count, .millisecondsPerSecond:
            return 0...LiveChartGeometry.niceCeiling(max(peak * 1.2, 1))
        case .celsius:
            let low = values.min() ?? peak
            return ChartDomain.fitted(min: low, max: peak, minimumSpan: 30, padding: 5, floor: 0)
        }
    }
}

/// Builds the standard set of memory metric cards from the current sample and a
/// history window. Both screens call this so the metrics, colours, ordering,
/// tooltips and explanations are defined exactly once.
/// The fixed Y scales the Dashboard's byte cards are drawn against: taken from
/// the loaded range once, so a new extreme cannot rescale a trace mid-window.
struct MemoryCardScale: Equatable {
    var free: ClosedRange<Double>
    var appMemory: ClosedRange<Double>
    var compressed: ClosedRange<Double>
    var cachedFiles: ClosedRange<Double>
    var swapUsed: ClosedRange<Double>
}

enum MemoryMetrics {
    /// The scales for `cards(system:window:scale:)`, from the window's peaks.
    static func scale(window: SystemHistoryWindow, total: UInt64) -> MemoryCardScale {
        let byteFloor = max(Double(total) * 0.05, 1)
        func domain(_ peak: Double?) -> ClosedRange<Double> {
            0...MenuChart.niceUpperBound(max((peak ?? 0) * 1.25, byteFloor))
        }
        return MemoryCardScale(
            free: domain(freeColumn(window, total: total).max()),
            appMemory: domain(window.peak(.appMemory)),
            compressed: domain(window.peak(.compressed)),
            cachedFiles: domain(window.peak(.cachedFiles)),
            swapUsed: domain(window.peak(.swapUsed)))
    }

    /// Free RAM over the window, derived as in `freeBytesNow`, as a column.
    private static func freeColumn(_ window: SystemHistoryWindow, total: UInt64) -> [Double] {
        let wired = window.values(.wired)
        let app = window.values(.appMemory)
        let compressed = window.values(.compressed)
        let cached = window.values(.cachedFiles)
        var out: [Double] = []
        out.reserveCapacity(wired.count)
        let totalBytes = Double(total)
        var i = wired.startIndex
        while i < wired.endIndex {
            let measured = wired[i] + app[i] + compressed[i] + cached[i]
            out.append(max(totalBytes - measured, 0))
            i += 1
        }
        return out
    }

    /// The Dashboard's headline cards from the live window.
    ///
    /// - Parameters:
    ///   - window: the trailing window the page is showing.
    ///   - scale: fixed Y scales from the loaded range (see `scale(window:total:)`);
    ///     derived from the window itself when nil.
    ///   - includeSamples: whether to carry the window's samples for the
    ///     detail sheet; a card driven by a live feed leaves them out.
    static func cards(
        system: SystemSample?, window: SystemHistoryWindow, scale: MemoryCardScale? = nil,
        includeSamples: Bool = true
    ) -> [MetricCardData] {
        let total = system?.totalRAM ?? 0
        let scale = scale ?? Self.scale(window: window, total: total)
        func column(_ values: ArraySlice<Double>) -> LiveColumn {
            LiveColumn(times: window.timestamps, values: values)
        }
        // Every sample: the sheet's chart reduces at draw time (rule 1).
        func samples(_ values: ArraySlice<Double>) -> [MetricSample] {
            guard includeSamples else { return [] }
            return LiveTrend.allPoints(column(values)).map {
                MetricSample(date: $0.date, value: $0.value)
            }
        }
        let free = freeColumn(window, total: total)
        var cards = [
            MetricCardData(
                label: "Pressure",
                value: system.map { "\(Int($0.pressurePercent.rounded()))%" },
                tint: system.map { $0.pressureLevel.color } ?? .secondary,
                samples: samples(window.values(.pressurePercent)),
                unit: .percent,
                yDomain: 0...100,
                help:
                    "How hard macOS is working to keep memory available, 0 to 100. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "macOS's own read on how hard the memory system is working, on a 0 to 100 scale. 0 to 33 is green and comfortable, 34 to 66 is yellow as it compresses and caches to cope, and 67 to 100 is red, where it swaps to disk and apps can slow down. It is the single number to watch.",
                    calculation:
                        "The colour band comes from the kernel's memory-pressure level. Within that band the exact position is set by how loaded memory is: 50 percent from compression (compressed memory over RAM, full at half your RAM), 30 percent from swap (swap over RAM, full at one times your RAM), and 20 percent from how fast compressed plus swap is rising. The value is the band floor plus that signal times 33."
                )
            ),
            MetricCardData(
                label: "Free",
                value: system.map { ByteFormat.string(freeBytesNow($0)) },
                tint: .green,
                samples: samples(free[...]),
                unit: .bytes,
                yDomain: scale.free,
                help: "RAM not held by any category below, ready for new work. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "RAM that is not currently held by the four categories below, so it is immediately available for new work. macOS deliberately keeps this low by using spare RAM as a file cache, so a small free figure is normal and healthy, not a problem.",
                    calculation:
                        "Your total installed RAM minus the four measured categories: free = total minus wired, app, compressed and cached files, never below zero. Derived this way so the parts always reconcile to your installed RAM exactly. This is the same as the dashboard's 'Free and available' slice."
                )
            ),
            MetricCardData(
                label: "App",
                value: system.map { ByteFormat.string($0.appMemory) },
                tint: .blue,
                samples: samples(window.values(.appMemory)),
                unit: .bytes,
                yDomain: scale.appMemory,
                help: "Memory apps are actively using, not reclaimable cache. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Memory that apps are actively using and that is not a reclaimable file cache. It is the closest match to Activity Monitor's 'App Memory'.",
                    calculation:
                        "Anonymous, app-allocated memory minus the part the system can drop on demand: app = max(internal minus purgeable, 0), read from the kernel's VM statistics and multiplied by the page size."
                )
            ),
            MetricCardData(
                label: "Compressed",
                value: system.map { ByteFormat.string($0.compressed) },
                tint: .orange,
                samples: samples(window.values(.compressed)),
                unit: .bytes,
                yDomain: scale.compressed,
                help: "RAM the compressor has squeezed to fit more in memory. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Memory the compressor has squeezed so more fits in RAM without going to disk. A little is normal; a lot, and rising, is an early sign of pressure.",
                    calculation:
                        "The compressor's page count times the page size: compressed = compressor page count times page size, read from the kernel's VM statistics."
                )
            ),
            MetricCardData(
                label: "Cached files",
                value: system.map { ByteFormat.string($0.cachedFiles) },
                tint: .teal,
                samples: samples(window.values(.cachedFiles)),
                unit: .bytes,
                yDomain: scale.cachedFiles,
                help:
                    "Spare RAM used as a benign file cache, released on demand. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Spare RAM that macOS is using to keep recently used files handy. This is not a problem: it is released the instant anything needs the space, so it should never be a cause for concern.",
                    calculation:
                        "File-backed pages plus purgeable pages, times the page size: cached = (external plus purgeable) times page size, from the kernel's VM statistics."
                )
            ),
            MetricCardData(
                label: "Swap",
                value: system.map { ByteFormat.string($0.swapUsed) },
                tint: .purple,
                samples: samples(window.values(.swapUsed)),
                unit: .bytes,
                yDomain: scale.swapUsed,
                help: "Memory moved out to disk because RAM filled up. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "Data the system has moved out to disk because RAM filled up. It is distinct from compression. A flat line at zero is ideal; a sustained climb under pressure is the real warning sign.",
                    calculation:
                        "Taken straight from the kernel's swap usage figure (vm.swapusage.xsu_used). Swap lives on disk, not in RAM, so it is shown on its own and is not part of the total-RAM split."
                )
            ),
        ]
        let columns: [ArraySlice<Double>] = [
            window.values(.pressurePercent), free[...], window.values(.appMemory),
            window.values(.compressed), window.values(.cachedFiles), window.values(.swapUsed),
        ]
        let minima: [SystemHistoryWindow.Column?] = [
            .pressurePercentMinimum, nil, .appMemoryMinimum, .compressedMinimum,
            .cachedFilesMinimum, .swapUsedMinimum,
        ]
        let maxima: [SystemHistoryWindow.Column?] = [
            .pressurePercentPeak, nil, .appMemoryPeak, .compressedPeak,
            .cachedFilesPeak, .swapUsedPeak,
        ]
        let durations = window.values(.bucketDuration)
        for index in cards.indices {
            // Only a figure with no stored extremes needs its own bounds.
            var rawBounds = columns[index]
            if maxima[index] == nil, durations.contains(where: { $0 > 0 }) {
                rawBounds =
                    zip(columns[index], durations).map { value, duration in
                        duration == 0 ? value : Double.nan
                    }[...]
            }
            cards[index].column = LiveColumn(
                times: window.timestamps, values: columns[index],
                highs: maxima[index].map { window.values($0) } ?? rawBounds,
                lows: minima[index].map { window.values($0) } ?? rawBounds,
                weights: window.values(.sampleCount), durations: durations)
        }
        return cards
    }

    /// Live "free and available": total RAM minus the four measured categories,
    /// so the headline value matches its own chart and the dashboard taxonomy.
    private static func freeBytesNow(_ s: SystemSample) -> UInt64 {
        let measured = s.wired &+ s.appMemory &+ s.compressed &+ s.cachedFiles
        return s.totalRAM > measured ? s.totalRAM - measured : 0
    }
}

/// The scalar CPU cards for the Processes-tab header, built as the same
/// `MetricCardData` the memory header uses so the two read alike. The per-core
/// grid is a separate card (`CPUCoreCard`); these are the total-usage and
/// load-average figures that flank it. The total-CPU sparkline comes from the
/// persisted `cpuLoad` history; the headline, split, and load come from the live
/// (smoothed) sample.
enum CPUMetrics {
    static func cards(
        cpu: CPUSample?, history: [SystemHistoryPoint], span: TimeInterval
    ) -> [MetricCardData] {
        // Every sample: the detail sheet's chart reduces at draw time (rule 1).
        let usageSamples = history.map {
            MetricSample(
                date: $0.date, value: $0.cpuLoad * 100, high: $0.effectivePeaks.cpuLoad * 100)
        }
        let coreCount = cpu?.cores.count ?? 0
        return [
            MetricCardData(
                label: "CPU Usage",
                value: cpu.map { "\(Int(($0.totalUsage * 100).rounded()))%" },
                tint: CPULevel(fraction: cpu?.totalUsage ?? 0).color,
                samples: usageSamples,
                unit: .percent,
                detail: cpu.map { cpu in
                    t(
                        "%1$@%% user · %2$@%% sys",
                        String(Int((cpu.userFraction * 100).rounded())),
                        String(Int((cpu.systemFraction * 100).rounded())))
                },
                help: "Share of total CPU capacity in use across every core. Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "How much of your Mac's total CPU capacity is in use right now, across all cores, from 0 to 100 percent. 100 percent means every logical core is fully busy.",
                    calculation:
                        "The busy fraction of each logical core (user plus system time over the tick, from the kernel's per-core tick counters) averaged across all cores, times 100. The split below is that same total divided into user-mode and system-mode (kernel) time."
                )
            ),
            MetricCardData(
                label: "Load average",
                value: cpu.map { String(format: "%.2f", $0.loadAverage1) },
                tint: loadTint(cpu),
                seriesLabel: "1 min",
                // No gauge: the header gives this card a live chart like the
                // others, and a card cannot have both. The Dashboard does not
                // use this card.

                unit: .percent,
                detail: cpu.map {
                    t(
                        "5 min %1$@ · 15 min %2$@", String(format: "%.2f", $0.loadAverage5),
                        String(format: "%.2f", $0.loadAverage15))
                },
                help:
                    "Processes competing to run, averaged over 1 minute (5 and 15-minute alongside). Click for details.",
                explanation: MetricExplanation(
                    meaning:
                        "The run-queue length (roughly how many processes are competing to run) averaged over the last minute, with the 5 and 15-minute figures beside it. A load near your core count (\(coreCount > 0 ? String(coreCount) : "the number of cores")) means the CPU is fully subscribed; well above it means work is queuing.",
                    calculation:
                        "Read straight from the kernel's load averages (the same numbers `uptime` reports). The chart draws the 1-minute load as the line and the 5 and 15-minute averages as fainter lines behind it, with full height at one process per core."
                )
            ),
        ]
    }

    /// Green/amber/red by 1-minute load relative to the core count: comfortable
    /// below ~0.7×, subscribed up to 1×, queuing above.
    static func loadColor(_ cpu: CPUSample?) -> Color { loadTint(cpu) }

    private static func loadTint(_ cpu: CPUSample?) -> Color {
        guard let cpu, !cpu.cores.isEmpty else { return .secondary }
        switch cpu.loadAverage1 / Double(cpu.cores.count) {
        case ..<0.7: return .green
        case ..<1.0: return .orange
        default: return .red
        }
    }
}
