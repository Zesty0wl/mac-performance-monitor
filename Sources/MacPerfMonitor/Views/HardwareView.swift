import AppKit
import MacPerfMonitorCore
import SwiftUI

/// The Hardware tab: this Mac's inventory as a searchable, browsable tree
/// with a visual overview. Every fact the system reports about the machine
/// (the chip and its cores, memory, displays, storage, battery, every bus and
/// the devices on it, the radios, the security state, the running kernel)
/// lives in one place. Nothing here follows the sampler's tick: the page is
/// read once when first opened and again only when Refresh is pressed.
struct HardwareView: View {
    @ObservedObject private var model = HardwareExplorerModel.shared
    @AppStorage(HardwareExplorerModel.leaveOutIdentifiersKey) private var leaveOutIdentifiers =
        false
    @FocusState private var searchFocused: Bool
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var sampler: SamplerModel

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            Divider()
            HSplitView {
                HardwareSidebar(model: model)
                    .frame(minWidth: 220, idealWidth: 270, maxWidth: 340)
                HardwareDetail(model: model)
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            model.refreshIfNeeded()
            model.watchPorts(true)
        }
        .onChange(of: appState.mainWindowVisible) { _, visible in
            if visible { model.refreshStorageIfStale() }
        }
        .onReceive(sampler.liveTick) {
            guard appState.mainWindowVisible else { return }
            model.refreshStorageIfStale(after: HardwareExplorerModel.storageOpenAge)
        }
        .onDisappear { model.watchPorts(false) }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Hardware")
                    .font(.title2.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            searchField
            status
            Button {
                model.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(model.isRefreshing)
            .keyboardShortcut("r", modifiers: .command)
            .help("Read the inventory again (Command-R)")
            Menu {
                Button("Copy as Text") { model.copyToPasteboard(model.reportText()) }
                Button("Save Report\u{2026}") { model.saveReport(json: false) }
                Button("Save JSON\u{2026}") { model.saveReport(json: true) }
                Divider()
                Toggle("Leave Out Serial Numbers and Addresses", isOn: $leaveOutIdentifiers)
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.capturedAt == nil)
        }
    }

    private var subtitle: String {
        let facts = model.facts
        var parts: [String] = []
        if let name = facts.productName { parts.append(name) }
        if let chip = facts.chipName { parts.append(chip) }
        if let memory = facts.memoryBytes {
            parts.append(ByteFormat.string(memory, fractionDigits: 0))
        }
        if parts.isEmpty {
            return model.isRefreshing ? t("Reading this Mac\u{2026}") : t("This Mac")
        }
        return parts.joined(separator: ", ")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search hardware", text: $model.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit {
                    if let first = model.hits.first { model.selectedID = first.node.id }
                }
                .onExitCommand { model.query = "" }
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.quaternary.opacity(0.5))
        )
        .frame(minWidth: 160, idealWidth: 260, maxWidth: 260)
        .background {
            // Command-F from anywhere on the page.
            Button("Search hardware") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .focusable(false)
                .accessibilityHidden(true)
        }
        .help("Search hardware (Command-F)")
    }

    @ViewBuilder
    private var status: some View {
        if model.isRefreshing {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading \(model.completed) of \(model.total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if let capturedAt = model.capturedAt {
            Text(
                "Updated \(capturedAt.formatted(date: Calendar.current.isDateInToday(capturedAt) ? .omitted : .abbreviated, time: .shortened))"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
        }
    }
}

// MARK: - Sidebar

private struct HardwareSidebar: View {
    @ObservedObject var model: HardwareExplorerModel

    var body: some View {
        List(selection: $model.selectedID) {
            if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                tree
            } else {
                results
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private var tree: some View {
        Label("Overview", systemImage: "rectangle.3.group")
            .tag(HardwareExplorerModel.overviewID)
        ForEach(HardwareInventory.specs) { spec in
            if let section = model.section(spec.id) {
                OutlineGroup([section.root], id: \.id, children: \.childrenOrNil) { node in
                    HardwareSidebarRow(node: node, isSection: node.id == section.id)
                        .tag(node.id)
                }
            } else {
                HStack {
                    Label(spec.title, systemImage: spec.systemImage)
                        .foregroundStyle(.secondary)
                    Spacer()
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        }
    }

    @ViewBuilder
    private var results: some View {
        let hits = model.hits
        if hits.isEmpty {
            Text(model.isRefreshing ? t("Still reading\u{2026}") : t("No matches"))
                .foregroundStyle(.secondary)
        } else {
            Section(hits.count == 1 ? t("1 match") : t("%@ matches", "\(hits.count)")) {
                ForEach(hits) { hit in
                    HardwareHitRow(hit: hit)
                        .tag(hit.node.id)
                }
            }
        }
    }
}

private struct HardwareSidebarRow: View {
    let node: HardwareNode
    let isSection: Bool

    var body: some View {
        HStack(spacing: 6) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.title)
                        .fontWeight(isSection ? .semibold : .regular)
                        .lineLimit(1)
                    if !isSection, let subtitle = node.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } icon: {
                Image(systemName: node.systemImage)
            }
            Spacer(minLength: 4)
            if !node.children.isEmpty {
                Text("\(node.children.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
            } else if isSection, node.properties.isEmpty {
                Text("None")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct HardwareHitRow: View {
    let hit: HardwareSearchHit

    /// The matching fact, or what the thing is when its name matched. An
    /// identifier is named but not shown.
    private var answer: String? {
        guard let first = hit.matchedProperties.first else { return hit.node.subtitle }
        return first.isIdentifier
            ? first.label : "\(first.label): \(first.value)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(hit.node.title, systemImage: hit.node.systemImage)
                .lineLimit(1)
            Text(([hit.sectionTitle] + hit.path.dropFirst()).joined(separator: " \u{203A} "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let answer {
                Text(answer)
                    .font(.caption)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Detail

private struct HardwareDetail: View {
    @ObservedObject var model: HardwareExplorerModel

    var body: some View {
        Group {
            if model.selectedID == HardwareExplorerModel.overviewID || model.selectedID == nil {
                HardwareOverviewView(model: model)
            } else if let id = model.selectedID, let node = model.node(withID: id) {
                HardwareNodeDetail(
                    node: node, path: model.path(to: id), section: model.sectionContaining(id),
                    query: model.query, model: model
                )
                // A page of its own: nothing uncovered on one device stays
                // uncovered on the next.
                .id(id)
            } else if model.isRefreshing {
                placeholder(t("Reading\u{2026}"))
            } else {
                placeholder(t("Select an item"))
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct HardwareNodeDetail: View {
    @AppStorage(HardwareExplorerModel.leaveOutIdentifiersKey) private var leaveOutIdentifiers =
        false
    let node: HardwareNode
    let path: [HardwareNode]
    let section: HardwareSection?
    let query: String
    @ObservedObject var model: HardwareExplorerModel

    private var isSectionRoot: Bool { node.id == section?.id }
    private func isFeatureList(_ node: HardwareNode) -> Bool {
        node.id.hasSuffix("/native/features")
    }
    /// A few items show what is in them straight away; more than that read
    /// better as a list to choose from. Ports keep their own pages, which
    /// lead with the diagnostics.
    private var showsChildrenInline: Bool {
        section?.id != "ports" && (1...4).contains(node.children.count)
    }

    /// The disks a person opens, ahead of the ones macOS mounts for itself.
    private var leadingChildren: [HardwareNode] {
        guard isSectionRoot, section?.id == "storage" else { return [] }
        let picked = node.children.filter { child in
            child.properties.contains {
                $0.label == t("Mount point") && ($0.value == "/" || $0.value.hasPrefix("/Volumes/"))
            }
        }
        return (1...4).contains(picked.count) ? picked : []
    }

    @ViewBuilder
    private func properties(of node: HardwareNode) -> some View {
        if isFeatureList(node) {
            HardwareFeatureCloud(properties: node.properties, query: query)
        } else {
            HardwarePropertyTable(
                node: node, query: query, model: model,
                hiddenGroup: port == nil ? nil : PortDiagnostics.propertyGroup)
        }
    }

    private func inlinePanel(_ child: HardwareNode) -> some View {
        HardwarePanel(
            verbatim: child.title, subtitle: child.subtitle, systemImage: child.systemImage
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if !child.properties.isEmpty { properties(of: child) }
                if !child.children.isEmpty {
                    HardwareChildList(children: child.children, model: model)
                }
            }
        }
    }
    /// The port this page shows, when it is one.
    private var port: HardwareFacts.PortSummary? {
        model.facts.ports?.first { $0.nodeID == node.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if path.count > 1 { breadcrumb }
                heading
                if let note = section?.note, isSectionRoot {
                    noteBanner(note)
                }
                if let port {
                    HardwarePanel("Diagnostics", systemImage: "stethoscope") {
                        PortFindingList(findings: port.findings)
                    }
                }
                if !node.properties.isEmpty {
                    HardwarePanel(
                        isFeatureList(node) ? "Features" : "Properties",
                        systemImage: isFeatureList(node) ? "checklist" : "list.bullet.rectangle"
                    ) {
                        properties(of: node)
                    }
                }
                if showsChildrenInline {
                    ForEach(node.children) { child in
                        inlinePanel(child)
                    }
                } else if !leadingChildren.isEmpty {
                    ForEach(leadingChildren) { child in
                        inlinePanel(child)
                    }
                    let shown = Set(leadingChildren.map(\.id))
                    HardwarePanel(
                        "Others", systemImage: "point.3.connected.trianglepath.dotted"
                    ) {
                        HardwareChildList(
                            children: node.children.filter { !shown.contains($0.id) }, model: model)
                    }
                } else if !node.children.isEmpty {
                    HardwarePanel(
                        isSectionRoot ? "Items" : "Attached",
                        systemImage: "point.3.connected.trianglepath.dotted"
                    ) {
                        HardwareChildList(children: node.children, model: model)
                    }
                }
                if node.properties.isEmpty, node.children.isEmpty {
                    Text(
                        isSectionRoot
                            ? "Nothing reported for this section." : "No details reported."
                    )
                    .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var breadcrumb: some View {
        HStack(spacing: 4) {
            ForEach(Array(path.enumerated()), id: \.element.id) { index, crumb in
                if index > 0 {
                    Text("\u{203A}")
                        .foregroundStyle(.tertiary)
                }
                Button(crumb.title) { model.selectedID = crumb.id }
                    .buttonStyle(.plain)
                    .foregroundStyle(index == path.count - 1 ? Color.primary : Color.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: node.systemImage)
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: 4) {
                Text(node.title)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                if let subtitle = node.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            Button {
                model.copy(node)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .help(
                leaveOutIdentifiers
                    ? "Copy this item as text, without serial numbers and addresses"
                    : "Copy this item and everything under it as text")
        }
    }

    private func noteBanner(_ note: String) -> some View {
        Label(note, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.yellow.opacity(0.12)))
    }
}

/// Label/value rows grouped by nested record, with click-to-copy and the
/// search term highlighted.
private struct HardwarePropertyTable: View {
    let node: HardwareNode
    let query: String
    @ObservedObject var model: HardwareExplorerModel
    /// A group drawn elsewhere on the page (a port's findings).
    var hiddenGroup: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(
                Array(node.propertyGroups.filter { $0 == nil || $0 != hiddenGroup }.enumerated()),
                id: \.offset
            ) { _, group in
                VStack(alignment: .leading, spacing: 4) {
                    if let group {
                        Text(group.uppercased())
                            .font(.caption2.weight(.semibold))
                            .tracking(0.6)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                    }
                    ForEach(Array(node.properties(in: group).enumerated()), id: \.offset) {
                        _, property in
                        HardwarePropertyRow(property: property, query: query, model: model)
                    }
                }
            }
        }
    }
}

/// "Show" and "Hide" for a covered value, naming it for VoiceOver.
struct HardwareRevealButton: View {
    let what: Text
    @Binding var isRevealed: Bool

    var body: some View {
        Button(isRevealed ? "Hide" : "Show") { isRevealed.toggle() }
            .buttonStyle(.link)
            .accessibilityLabel(
                Text(isRevealed ? "Hide" : "Show") + Text(verbatim: ", ") + what)
    }
}

private struct HardwarePropertyRow: View {
    let property: HardwareProperty
    let query: String
    @ObservedObject var model: HardwareExplorerModel
    @State private var hovering = false
    @State private var isRevealed = false

    private var highlighted: Bool {
        HardwareSearch.highlights(property.label + " " + property.value, query: query)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(property.label)
                .foregroundStyle(.secondary)
                .frame(width: 200, alignment: .leading)
                .lineLimit(2)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !property.isCovered || isRevealed {
                    Text(property.value)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if property.isCovered {
                    HardwareRevealButton(what: Text(property.label), isRevealed: $isRevealed)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.copyToPasteboard(property.value)
            } label: {
                Image(systemName: "doc.on.doc")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .help("Copy value")
        }
        .font(.callout)
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(
                    highlighted
                        ? Color.yellow.opacity(0.22)
                        : (hovering ? Color.primary.opacity(0.04) : .clear))
        )
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Copy Value") { model.copyToPasteboard(property.value) }
            Button(
                "Copy \u{201C}\(property.label): \(property.isCovered && !isRevealed ? "\u{2026}" : property.value)\u{201D}"
            ) {
                model.copyToPasteboard("\(property.label): \(property.value)")
            }
        }
    }
}

/// A port's findings, warnings first, or a clean bill of health.
struct PortFindingList: View {
    let findings: [PortFinding]

    var body: some View {
        if findings.isEmpty {
            Label("No problems found", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(findings.sorted { $0.severity == .warning && $1.severity != .warning }) {
                    finding in
                    let tint: Color = finding.severity == .warning ? .orange : .blue
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(
                            systemName: finding.severity == .warning
                                ? "exclamationmark.triangle.fill" : "info.circle.fill"
                        )
                        .foregroundStyle(tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(finding.title)
                                .font(.callout.weight(.semibold))
                            Text(finding.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(tint.opacity(0.1))
                    )
                    .textSelection(.enabled)
                }
            }
        }
    }
}

/// Supported features as tags, unsupported ones listed quietly below.
private struct HardwareFeatureCloud: View {
    let properties: [HardwareProperty]
    let query: String

    var body: some View {
        // Compare against the same translated word the reader sees, not the
        // English literal. HardwareNativeReaders sets this value with
        // t("Supported"), so on a Chinese system it is "支持" and an English
        // comparison matches nothing: every ISA feature would be reported as
        // unsupported.
        let supportedValue = t("Supported")
        let supported = properties.filter { $0.value == supportedValue }
        let missing = properties.filter { $0.value != supportedValue }
        VStack(alignment: .leading, spacing: 12) {
            Text("\(supported.count) supported")
                .font(.caption)
                .foregroundStyle(.secondary)
            HardwareFlowLayout(spacing: 6) {
                ForEach(supported, id: \.label) { feature in
                    Text(feature.label)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                isHit(feature)
                                    ? Color.yellow.opacity(0.35) : Color.accentColor.opacity(0.12))
                        )
                        .textSelection(.enabled)
                }
            }
            if !missing.isEmpty {
                Text(t("Not supported: %@", missing.map(\.label).joined(separator: ", ")))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
        }
    }

    private func isHit(_ property: HardwareProperty) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return !needle.isEmpty && property.label.localizedCaseInsensitiveContains(needle)
    }
}

private struct HardwareChildList: View {
    let children: [HardwareNode]
    @ObservedObject var model: HardwareExplorerModel

    var body: some View {
        VStack(spacing: 2) {
            ForEach(children) { child in
                HardwareChildRow(node: child) { model.selectedID = child.id }
            }
        }
    }
}

private struct HardwareChildRow: View {
    let node: HardwareNode
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: node.systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.title)
                        .lineLimit(1)
                    if let subtitle = node.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if !node.children.isEmpty {
                    Text(t("%@ inside", "\(node.children.count)"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hovering ? Color.accentColor.opacity(0.12) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Shared chrome

/// The panel card every Hardware page uses, matching the other tabs.
struct HardwarePanel<Content: View>: View {
    let title: Text
    var subtitle: String? = nil
    let systemImage: String
    var action: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    init(
        _ title: LocalizedStringKey, systemImage: String, action: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = Text(title)
        self.systemImage = systemImage
        self.action = action
        self.content = content
    }

    /// A panel named after a device, which is never translated.
    init(
        verbatim title: String, subtitle: String?, systemImage: String,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = Text(verbatim: title)
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                title
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let action {
                    Button(action: action) {
                        HStack(spacing: 3) {
                            Text("Details")
                            Image(systemName: "chevron.right")
                                .imageScale(.small)
                        }
                        .font(.callout)
                        .fixedSize()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(Text("Details") + Text(verbatim: ", ") + title)
                }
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

/// Wraps its children onto as many lines as they need.
struct HardwareFlowLayout: Layout {
    var spacing: CGFloat = 6
    /// Give every item in a row the row's height, so a row of blocks lines
    /// up along the bottom as well as the top. Items must accept the extra
    /// height (a `maxHeight: .infinity` frame) for it to show.
    var equalHeights = false

    private struct Row {
        var indices: [Int] = []
        var height: CGFloat = 0
    }

    /// Wrap into rows at `width`; unconstrained (an ideal-size probe, as
    /// `ViewThatFits` makes) means the narrowest layout that fits the widest
    /// item, so a row of cards can still sit beside this one and the real
    /// proposal decides the wrap.
    private func rows(for subviews: Subviews, width: CGFloat?, sizes: [CGSize]) -> [Row] {
        let limit = width ?? sizes.map(\.width).max() ?? 0
        var rows: [Row] = [Row()]
        var x: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if x + size.width > limit, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
                x = 0
            }
            rows[rows.count - 1].indices.append(index)
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            x += size.width + spacing
        }
        return rows
    }

    /// Each item's ideal size. It does not depend on the proposal, and SwiftUI
    /// asks for `sizeThatFits` several times per pass (`ViewThatFits` probes,
    /// the scroll view, then the real proposal) before placing, so measuring
    /// every block once per subview change instead of on each call takes a
    /// noticeable share off opening the Hardware tab. SwiftUI rebuilds the
    /// cache whenever the subviews change.
    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]
    )
        -> CGSize
    {
        let sizes = cache
        let rows = rows(for: subviews, width: proposal.width, sizes: sizes)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        let width = proposal.width ?? sizes.map(\.width).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]
    ) {
        let sizes = cache
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width, sizes: sizes) {
            var x = bounds.minX
            for index in row.indices {
                let size = sizes[index]
                let height = equalHeights ? row.height : size.height
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: size.width, height: height))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
}

/// Tiles of equal width that fill the row, as many across as fit, each row as
/// tall as its tallest tile. A last row that is not full keeps the width.
struct HardwareTileGrid: Layout {
    var minTileWidth: CGFloat
    var spacing: CGFloat

    private func columns(_ width: CGFloat, count: Int) -> Int {
        min(max(1, Int((width + spacing) / (minTileWidth + spacing))), max(count, 1))
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> (tile: CGFloat, heights: [CGFloat]) {
        let across = columns(width, count: subviews.count)
        let tile = (width - spacing * CGFloat(across - 1)) / CGFloat(across)
        let heights = stride(from: 0, to: subviews.count, by: across).map { start in
            subviews[start..<min(start + across, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }
                .max() ?? 0
        }
        return (tile, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(
            by: CGSize(width: minTileWidth, height: 0)
        ).width
        guard width.isFinite else { return CGSize(width: minTileWidth, height: 0) }
        let heights = rows(subviews, width: width).heights
        return CGSize(
            width: width,
            height: heights.reduce(0, +) + spacing * CGFloat(max(heights.count - 1, 0)))
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let (tile, heights) = rows(subviews, width: bounds.width)
        let across = columns(bounds.width, count: subviews.count)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            for column in 0..<across where row * across + column < subviews.count {
                subviews[row * across + column].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (tile + spacing), y: y),
                    proposal: ProposedViewSize(width: tile, height: height))
            }
            y += height + spacing
        }
    }
}
