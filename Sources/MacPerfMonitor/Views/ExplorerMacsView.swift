import MacPerfMonitorCore
import MacPerfMonitorRemote
import SwiftUI

/// Explorer's list of Macs: this one, then each paired Mac with its state.
/// Click one to see it, or compare several.
struct ExplorerMacsSection: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @ObservedObject var explorer: DataExplorerModel
    let investigate: (RemoteMac, MacPerfMonitorCore.Alert) -> Void
    @State private var isAdding = false

    private static let rowHeight: CGFloat = 30
    private static let visibleRows = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if remote.macs.isEmpty {
                Button {
                    isAdding = true
                } label: {
                    Label("Add a Mac\u{2026}", systemImage: "plus").font(.callout)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("See another Mac on this network in Explorer")
                .accessibilityIdentifier("explorer.addMac")
            } else {
                header
                let count = remote.macs.count + 1
                ScrollView {
                    VStack(spacing: 0) {
                        thisMac.frame(height: Self.rowHeight)
                        ForEach(remote.macs) { mac in
                            RemoteMacRow(
                                mac: mac, explorer: explorer,
                                investigate: { investigate(mac, $0) }
                            )
                            .frame(height: Self.rowHeight)
                        }
                    }
                }
                .frame(height: Self.rowHeight * CGFloat(min(count, Self.visibleRows)))
                .scrollDisabled(count <= Self.visibleRows)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .sheet(isPresented: $isAdding) { AddMacSheet() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Macs").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Toggle(
                "Compare",
                isOn: Binding(
                    get: { remote.isComparing }, set: { remote.setComparing($0) })
            )
            .toggleStyle(.button).controlSize(.small)
            .help("Draw one line for each ticked Mac")
            .accessibilityIdentifier("explorer.compareMacs")
            Button {
                isAdding = true
            } label: {
                Image(systemName: "plus").frame(width: 20, height: 20)
            }
            .buttonStyle(.plain).help("Add a Mac").accessibilityLabel("Add a Mac")
        }
    }

    private var thisMac: some View {
        MacRow(
            name: t("This Mac"), detail: ThisMac.name, dot: .green,
            isChosen: remote.isComparing ? remote.comparesThisMac : remote.selectedID == nil,
            isComparing: remote.isComparing,
            isFull: remote.comparisonCount >= RemoteMonitoring.comparisonLimit,
            tint: explorer.color(forMac: ExplorerMacs.thisMacID)
        ) {
            remote.isComparing ? remote.toggleCompared(nil) : remote.select(nil)
        } trailing: {
            EmptyView()
        }
    }
}

enum ExplorerMacs {
    static let thisMacID = "this-mac"
}

private struct RemoteMacRow: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @ObservedObject var mac: RemoteMac
    @ObservedObject var explorer: DataExplorerModel
    let investigate: (MacPerfMonitorCore.Alert) -> Void
    @State private var confirmsRemoval = false

    var body: some View {
        MacRow(
            name: mac.name, detail: detail, dot: dot,
            isChosen: remote.isComparing
                ? remote.comparedIDs.contains(mac.id) : remote.selectedID == mac.id,
            isComparing: remote.isComparing,
            isFull: remote.comparisonCount >= RemoteMonitoring.comparisonLimit,
            tint: explorer.color(forMac: mac.id.description)
        ) {
            remote.isComparing ? remote.toggleCompared(mac.id) : remote.select(mac.id)
        } trailing: {
            if !mac.alerts.isEmpty {
                Menu {
                    ForEach(mac.alerts) { alert in
                        Button(alert.title) { investigate(alert) }
                    }
                } label: {
                    Label(String(mac.alerts.count), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Active warnings on this Mac")
                .accessibilityLabel(t("Warnings: %@", String(mac.alerts.count)))
            }
        }
        .contextMenu {
            Toggle(
                "Notify me about warnings",
                isOn: Binding(
                    get: { mac.record.notifies }, set: { remote.setNotifies($0, for: mac) }))
            Divider()
            Button("Remove\u{2026}", role: .destructive) { confirmsRemoval = true }
        }
        .confirmationDialog(
            t("Remove %@?", mac.name), isPresented: $confirmsRemoval
        ) {
            Button("Remove", role: .destructive) { remote.removeMac(mac.id) }
        } message: {
            Text(
                "You will need a new pairing code to see it again. Its history stays on that Mac.")
        }
    }

    private var dot: Color {
        switch mac.state {
        case .online: return .green
        case .connecting, .idle: return .secondary
        case .offline: return .red
        }
    }

    private var detail: String {
        switch mac.state {
        case .online: return mac.record.chip
        case .connecting, .idle: return t("Connecting\u{2026}")
        case .offline(let reason): return t("Offline") + ". " + reason
        }
    }
}

private struct MacRow<Trailing: View>: View {
    let name: String
    let detail: String
    let dot: Color
    let isChosen: Bool
    let isComparing: Bool
    let isFull: Bool
    let tint: Color
    let action: () -> Void
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            Button(action: action) {
                HStack(spacing: 7) {
                    if isComparing {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isChosen ? tint : .secondary)
                    }
                    Text(name).font(.callout.weight(isChosen ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Circle().fill(dot).frame(width: 7, height: 7)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isComparing && isFull && !isChosen)
            .accessibilityLabel(name)
            .accessibilityValue(detail)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            trailing
        }
        .padding(.horizontal, 7)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isChosen && !isComparing ? Color.accentColor.opacity(0.16) : .clear)
        )
        .help(detail)
    }
}

/// Which Mac the charts belong to, always beside the time range.
struct ExplorerMacLabel: View {
    @ObservedObject var mac: RemoteMac

    var body: some View {
        Label(mac.name, systemImage: "desktopcomputer")
            .font(.caption.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            .accessibilityIdentifier("explorer.macName")
    }
}

/// What somebody should know about a remote Mac's readings before trusting
/// them, in the status bar.
struct ExplorerMacNotes: View {
    @ObservedObject var mac: RemoteMac

    var body: some View {
        if case .offline(let reason) = mac.state {
            Label("Offline", systemImage: "wifi.slash").foregroundStyle(.orange).help(reason)
        }
        if abs(mac.clockOffset) >= 1 {
            Label(
                t("Clock differs by %@", TrendStatistics.duration(abs(mac.clockOffset))),
                systemImage: "clock.badge.exclamationmark"
            )
            .help("Times are corrected to match this Mac.")
        }
        if let status = mac.status, status.unreadableProcesses > 0 {
            Label("System processes not recorded", systemImage: "eye.slash")
                .help("Turn on Full Coverage in Settings on that Mac to record them.")
        }
    }
}

/// Each Mac's average for every chart, as bars, so that an uneven one stands
/// out without reading the numbers.
struct ExplorerBalanceList: View {
    @ObservedObject var explorer: DataExplorerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Average for each Mac").font(.subheadline.weight(.semibold))
            ForEach(explorer.lanes) { lane in
                if let shares = explorer.shares[lane.id] { section(lane, shares) }
            }
            if explorer.lanes.contains(where: { $0.id == "gpu" }) {
                Text(
                    "Averages cover the visible time. GPU use is a share of each Mac's own GPU, so the same figure on a larger GPU is more work."
                )
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("explorer.balance")
    }

    private func section(_ lane: ExplorerLane, _ shares: [ComparedShare]) -> some View {
        let unit = lane.definition.unit
        let known = shares.compactMap(\.average)
        let odd = ComparedShare.odd(shares, unit: unit)
        let full = lane.definition.fixedDomain?.upperBound ?? known.max() ?? 0
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Button(lane.definition.title) { explorer.selectedLaneID = lane.id }
                    .buttonStyle(.plain).font(.caption.weight(.semibold))
                Spacer(minLength: 6)
                if known.count > 1, let low = known.min(), let high = known.max() {
                    Text(t("Spread %@", spread(high - low, unit: unit)))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .help("Highest minus lowest")
                }
            }
            ForEach(shares) { share in
                row(share, full: full, unit: unit, away: odd?.id == share.id ? odd?.by : nil)
            }
        }
    }

    private func row(
        _ share: ComparedShare, full: Double, unit: ExplorerUnit, away: Double?
    ) -> some View {
        let color = explorer.color(forMac: share.id)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(share.name).lineLimit(1)
                Spacer(minLength: 6)
                if let watts = share.gpuWatts {
                    Text(ExplorerUnit.watts.format(watts)).foregroundStyle(.secondary)
                }
                Text(share.average.map(unit.format) ?? t("No data")).fontWeight(.medium)
            }
            .font(.callout.monospacedDigit())
            Capsule().fill(.quaternary).frame(height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { geometry in
                        let part = full > 0 ? min(1, max(0, (share.average ?? 0) / full)) : 0
                        Capsule().fill(color).frame(width: geometry.size.width * part)
                    }
                }
                .accessibilityHidden(true)
            if let away {
                Label(
                    away < 0
                        ? t("%@ below the others", spread(-away, unit: unit))
                        : t("%@ above the others", spread(away, unit: unit)),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption).foregroundStyle(.orange)
            }
            if let problem = explorer.comparisonProblems[share.id] {
                Text(problem).font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(share.chip)
        .accessibilityElement(children: .combine)
    }

    private func spread(_ value: Double, unit: ExplorerUnit) -> String {
        if case .index = unit { return t("%@ points", String(format: "%.1f", value)) }
        if case .percent = unit { return t("%@ points", String(format: "%.1f", value)) }
        if case .celsius = unit { return String(format: "%.1f\u{B0}", value) }
        return unit.format(value)
    }
}

/// Paste a pairing code to add a Mac.
struct AddMacSheet: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var problem: String?
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Mac").font(.title3.weight(.semibold))
            Text(
                "On the other Mac, open Settings > Sharing in this app, turn sharing on and choose Pair a Viewer. Copy the code and paste it here."
            )
            .fixedSize(horizontal: false, vertical: true)
            TextField("Pairing code", text: $code, axis: .vertical)
                .font(.callout.monospaced()).lineLimit(4...6)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("addMac.code")
            DisclosureGroup("From Terminal") {
                Text(
                    "On a Mac without a screen, sign in over SSH and run these. The second prints a code."
                )
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Text(
                    verbatim:
                        "\"\(AgentGuide.mpmPath)\" share on\n\"\(AgentGuide.mpmPath)\" share pair"
                )
                .font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                    Text("If macOS asks about devices on your local network, choose Allow.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || code.isEmpty)
            }
        }
        .padding(20).frame(width: 440)
    }

    private func add() {
        isWorking = true
        problem = nil
        Task {
            do {
                let mac = try await remote.addMac(code)
                if !remote.isComparing { remote.select(mac.id) }
                dismiss()
            } catch {
                problem = RemoteWording.describe(error)
            }
            isWorking = false
        }
    }
}
