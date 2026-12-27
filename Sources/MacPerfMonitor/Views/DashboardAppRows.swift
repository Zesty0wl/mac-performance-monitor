import AppKit
import MacPerfMonitorCore
import SwiftUI

/// The rows of "What's using this Mac". They change every couple of seconds, so
/// they are drawn by AppKit in place: the same list in SwiftUI laid the whole
/// page out again on each change.
struct DashboardAppRows: NSViewRepresentable {
    static let rows = 7
    static let rowHeight: CGFloat = 26

    let now: DashboardNow
    let metric: AppUseMetric
    let overRange: Bool
    let recorded: [ProcessConsumer]?
    let open: (ProcessIdentity) -> Void

    func makeNSView(context: Context) -> DashboardAppRowsView {
        let view = DashboardAppRowsView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: DashboardAppRowsView, context: Context) {
        view.configure(self)
    }

    static func dismantleNSView(_ view: DashboardAppRowsView, coordinator: ()) {
        view.detach()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: DashboardAppRowsView, context: Context
    ) -> CGSize? {
        CGSize(width: proposal.width ?? 260, height: Self.rowHeight * CGFloat(Self.rows))
    }

    /// The rows to show, or nil while there is nothing to rank yet.
    func ranked() -> [DashboardAppRow]? {
        var rows: [(id: ProcessIdentity, name: String, path: String?, count: Int, value: Double)]
        if overRange {
            guard let recorded else { return nil }
            rows = recorded.map {
                ($0.identity, $0.labeledName, $0.executablePath, 1, metric.value($0))
            }
        } else {
            guard let apps = now.apps else { return nil }
            rows = apps.map { ($0.id, $0.name, $0.path, $0.count, metric.value($0)) }
        }
        rows = Array(
            rows.filter { $0.value >= metric.floor }
                .sorted { ($0.value, $1.name) > ($1.value, $0.name) }.prefix(Self.rows))
        let top = max(rows.first?.value ?? 1, .leastNonzeroMagnitude)
        return rows.map {
            DashboardAppRow(
                id: $0.id, name: $0.name, path: $0.path, count: $0.count,
                text: metric.format($0.value), share: $0.value / top)
        }
    }
}

struct DashboardAppRow: Equatable {
    var id: ProcessIdentity
    var name: String
    var path: String?
    var count: Int
    var text: String
    /// Of the largest row, for the bar.
    var share: Double
}

final class DashboardAppRowsView: NSView {
    private(set) var buttons: [DashboardAppRowButton] = []
    let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var source: DashboardAppRows?
    private var observation: UUID?

    init() {
        super.init(frame: .zero)
        for _ in 0..<DashboardAppRows.rows {
            let button = DashboardAppRowButton()
            button.target = self
            button.action = #selector(pressed(_:))
            buttons.append(button)
            addSubview(button)
        }
        message.font = .preferredFont(forTextStyle: .callout)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(message)
        addSubview(spinner)
        setAccessibilityElement(false)
    }

    /// Top to bottom, whatever order the buttons were made in.
    override func accessibilityChildren() -> [Any]? {
        buttons.filter { !$0.isHidden } + (message.isHidden ? [] : [message])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { detach() }

    override var isFlipped: Bool { true }

    func configure(_ next: DashboardAppRows) {
        if source?.now !== next.now {
            detach()
            observation = next.now.observeApps { [weak self] in self?.refresh() }
        }
        source = next
        refresh()
    }

    func detach() {
        if let observation { source?.now.stopObservingApps(observation) }
        observation = nil
    }

    private func refresh() {
        guard let source else { return }
        let rows = source.ranked()
        // An app keeps its button when the order changes, and so does the
        // keyboard's or VoiceOver's place on it: a press must open the app it
        // was aimed at, not the one that has just moved there.
        var free = buttons
        var ordered: [DashboardAppRowButton?] = (rows ?? []).map { row in
            free.firstIndex { $0.row?.id == row.id }.map { free.remove(at: $0) }
        }
        for index in ordered.indices where ordered[index] == nil {
            ordered[index] = free.removeFirst()
        }
        let next = ordered.compactMap { $0 } + free
        if next != buttons {
            buttons = next
            needsLayout = true
        }
        for (index, button) in buttons.enumerated() {
            button.show(rows.flatMap { index < $0.count ? $0[index] : nil })
        }
        if rows == nil { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let text =
            rows?.isEmpty == true
            ? (source.overRange
                ? t("No recorded processes for this range.")
                : t("Nothing is using this right now."))
            : ""
        if message.stringValue != text { message.stringValue = text }
        message.isHidden = text.isEmpty
    }

    override func layout() {
        super.layout()
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(
                x: 0, y: CGFloat(index) * DashboardAppRows.rowHeight, width: bounds.width,
                height: DashboardAppRows.rowHeight)
        }
        message.frame = NSRect(x: 0, y: bounds.midY - 18, width: bounds.width, height: 36)
        spinner.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
    }

    @objc private func pressed(_ sender: DashboardAppRowButton) {
        guard let row = sender.pressedRow ?? sender.row else { return }
        source?.open(row.id)
    }
}

/// One row as a real button, so keyboard focus, tooltips and VoiceOver work.
final class DashboardAppRowButton: NSButton {
    private(set) var row: DashboardAppRow?
    /// What the row showed when the mouse went down on it.
    private(set) var pressedRow: DashboardAppRow?

    override func mouseDown(with event: NSEvent) {
        pressedRow = row
        super.mouseDown(with: event)
        pressedRow = nil
    }

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        isHidden = true
        setAccessibilityHelp(t("Opens it in Processes."))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }

    func show(_ next: DashboardAppRow?) {
        guard next != row else { return }
        row = next
        isHidden = next == nil
        guard let next else { return }
        setAccessibilityLabel(next.name)
        setAccessibilityValue(next.text as NSString)
        toolTip =
            next.count > 1
            ? t("%1$@: %2$@, %3$d processes", next.name, next.text, next.count)
            : t("%1$@: %2$@", next.name, next.text)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let row else { return }
        let height = bounds.height
        NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.24 : 0.12).setFill()
        NSBezierPath(
            roundedRect: NSRect(
                x: 0, y: 2, width: max(4, bounds.width * row.share), height: height - 4),
            xRadius: 5, yRadius: 5
        ).fill()
        ProcessIconProvider.shared.icon(forPath: row.path).draw(
            in: NSRect(x: 6, y: (height - 16) / 2, width: 16, height: 16), from: .zero,
            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)

        let size = NSFont.preferredFont(forTextStyle: .callout).pointSize
        let value = NSAttributedString(
            string: row.text,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        let valueSize = value.size()
        let valueX = bounds.width - 6 - ceil(valueSize.width)
        value.draw(at: NSPoint(x: valueX, y: (height - valueSize.height) / 2))

        let count =
            row.count > 1
            ? NSAttributedString(
                string: "\(row.count)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(
                        ofSize: NSFont.preferredFont(forTextStyle: .caption2).pointSize,
                        weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]) : nil
        let countSize = count?.size() ?? .zero
        let badge = count == nil ? 0 : ceil(countSize.width) + 10

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let name = NSAttributedString(
            string: row.name,
            attributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style,
            ])
        let nameSize = name.size()
        let room = max(0, valueX - 6 - 29 - (badge > 0 ? badge + 7 : 0))
        let width = min(ceil(nameSize.width), room)
        name.draw(
            in: NSRect(
                x: 29, y: (height - nameSize.height) / 2, width: width, height: nameSize.height))
        if let count {
            let box = NSRect(
                x: 29 + width + 7, y: (height - countSize.height - 2) / 2, width: badge,
                height: countSize.height + 2)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
            count.draw(at: NSPoint(x: box.minX + 5, y: box.minY + 1))
        }
    }
}
