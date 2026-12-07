import AppKit
import MacPerfMonitorCore

struct CombinedMenuBarReadout: Equatable {
    var metric: MenuBarMetric
    var value: String
    var secondaryValue: String?
    var isAlarm: Bool
    /// Whether the cell keeps room on its left for the red memory growth
    /// marker. The read-out image is a template and cannot carry colour, so the
    /// status item lays the red triangle over that room.
    var showsLeakMarker = false
}

extension MenuBarMetric {
    /// Only RAM carries the memory growth marker, and only while a memory
    /// growth (leak) alert is active: it follows that alert, and so its switch
    /// in Settings. Like the red badge, it stays while the alert is snoozed.
    func showsLeakMarker(in activeKinds: Set<Alert.Kind>) -> Bool {
        self == .pressure && activeKinds.contains(.leak)
    }

    func isAlarm(in activeKinds: Set<Alert.Kind>) -> Bool {
        switch self {
        case .pressure:
            return !activeKinds.isDisjoint(with: [
                .criticalPressure, .swap, .processCeiling, .leak,
            ])
        case .cpu:
            return !activeKinds.isDisjoint(with: [.highCPU, .sustainedProcessCPU])
        case .temperature:
            return activeKinds.contains(.thermalThrottle)
        case .gpu:
            return activeKinds.contains(.highGPU)
        case .freeSpace:
            return activeKinds.contains(.lowDiskSpace)
        case .energy, .network, .disk:
            return false
        }
    }
}

@MainActor
enum CombinedMenuBarReadouts {
    static func current(
        for metrics: [MenuBarMetric], model: SamplerModel, memoryReadout: MemoryReadout
    ) -> [CombinedMenuBarReadout] {
        metrics.map { metric in
            let values = values(for: metric, model: model, memoryReadout: memoryReadout)
            return CombinedMenuBarReadout(
                metric: metric, value: values.0, secondaryValue: values.1,
                isAlarm: metric.isAlarm(in: model.activeAlertKinds),
                showsLeakMarker: metric.showsLeakMarker(in: model.activeAlertKinds))
        }
    }

    private static func values(
        for metric: MenuBarMetric, model: SamplerModel, memoryReadout: MemoryReadout
    ) -> (String, String?) {
        switch metric {
        case .pressure:
            let value = model.liveSystem.map { memoryReadout.text(for: $0) } ?? "--"
            return (value, nil)
        case .cpu:
            let value = model.smoothedCPU.map { "\(Int(($0.totalUsage * 100).rounded()))%" } ?? "--"
            return (value, nil)
        case .gpu:
            let value = model.smoothedGPUUtilization.map { "\(Int($0.rounded()))%" } ?? "--"
            return (value, nil)
        case .energy:
            guard let battery = model.latestBattery else { return ("--", nil) }
            if battery.isPresent {
                return ("\(Int(battery.chargePercent.rounded()))%", nil)
            }
            let watts = battery.systemPowerWatts
            return (watts > 0 ? "\(Int(watts.rounded()))W" : "--", nil)
        case .temperature:
            // The hottest CPU die sensor; bare degree sign to keep the strip
            // narrow (the panel spells out the domains and units).
            let value = (model.liveSystem?.cpuDieC).map { TemperatureFormat.degrees($0) } ?? "--"
            return (value, nil)
        case .network:
            guard let rates = model.smoothedNetworkRates else { return ("--↓", "--↑") }
            return (
                "\(ByteFormat.rateCompact(rates.inBytesPerSec))↓",
                "\(ByteFormat.rateCompact(rates.outBytesPerSec))↑"
            )
        case .disk:
            guard let rates = model.smoothedDiskRates else { return ("--↓", "--↑") }
            return (
                "\(ByteFormat.rateCompact(rates.readBytesPerSec))↓",
                "\(ByteFormat.rateCompact(rates.writeBytesPerSec))↑"
            )
        case .freeSpace:
            // Same compact scale as the rates ("42G", "1.2T"): the cell has no
            // room for "GB", and the dropdown spells it out.
            let value = (model.liveSystem?.bootVolumeUsableBytes).map {
                ByteFormat.rateCompact(Double($0))
            }
            return (value ?? "--", nil)
        }
    }
}

@MainActor
enum CombinedMenuBarImage {
    private static let stripSeparatorWidth: CGFloat = 1.5
    /// Shared menu-bar item height so Focus and Strip cells align.
    private static let itemHeight: CGFloat = 22
    /// Matched figure size for every two-line cell (caption+value and ↓/↑).
    private static let stackedFigureSize: CGFloat = 9.5
    /// The red memory growth marker: the same 12 point triangle as the alerts
    /// marker, with a 2 point gap before the cell it marks.
    static let leakMarkerSize: CGFloat = 12
    static let leakMarkerGap: CGFloat = 2
    // One layout per metric, not one per changing readout value.
    private static var layoutCache:
        [MenuBarMetric: (readout: CombinedMenuBarReadout, layout: CellLayout)] = [:]
    static var cachedLayoutCount: Int { layoutCache.count }

    static func image(
        readouts: [CombinedMenuBarReadout], presentation: MenuBarPresentation
    ) -> NSImage {
        let image =
            switch presentation {
            case .focus:
                readouts.first.map(focusImage(readout:)) ?? NSImage(size: .zero)
            case .strip:
                stripImage(readouts: readouts)
            }
        // A status item is mirrored to every display. Template tinting lets each
        // menu bar choose its own contrasting color instead of sharing pixels
        // baked for whichever display was active on the last sample.
        image.isTemplate = true
        return image
    }

    static func metric(
        at imageX: CGFloat, readouts: [CombinedMenuBarReadout],
        presentation: MenuBarPresentation
    ) -> MenuBarMetric? {
        guard let first = readouts.first else { return nil }
        guard presentation == .strip else { return first.metric }

        let layouts = readouts.map { layout(for: $0) }
        var x: CGFloat = 0
        for index in readouts.indices {
            let end = x + layouts[index].width
            if imageX <= end { return readouts[index].metric }
            if index < readouts.count - 1 {
                let separatorEnd = end + stripSeparatorWidth
                if imageX < separatorEnd {
                    return imageX - end < stripSeparatorWidth / 2
                        ? readouts[index].metric : readouts[index + 1].metric
                }
                x = separatorEnd
            }
        }

        return readouts.last?.metric
    }

    /// Where the red memory growth marker goes, in the item image's coordinates:
    /// one rectangle for each cell that keeps room for it, in the room on that
    /// cell's left, vertically centred.
    static func leakMarkerRects(
        readouts: [CombinedMenuBarReadout], presentation: MenuBarPresentation
    ) -> [NSRect] {
        func marker(atX x: CGFloat) -> NSRect {
            NSRect(
                x: x, y: (itemHeight - leakMarkerSize) / 2,
                width: leakMarkerSize, height: leakMarkerSize)
        }
        switch presentation {
        case .focus:
            guard let first = readouts.first, first.showsLeakMarker else { return [] }
            return [marker(atX: 0)]
        case .strip:
            var rects: [NSRect] = []
            var x: CGFloat = 0
            for readout in readouts {
                if readout.showsLeakMarker { rects.append(marker(atX: x)) }
                x += layout(for: readout).width + stripSeparatorWidth
            }
            return rects
        }
    }

    /// The room a cell keeps on its left for the leak marker, or 0.
    private static func leadingRoom(for readout: CombinedMenuBarReadout) -> CGFloat {
        readout.showsLeakMarker ? leakMarkerSize + leakMarkerGap : 0
    }

    private static func focusImage(readout: CombinedMenuBarReadout) -> NSImage {
        let color = NSColor.black
        let lead = leadingRoom(for: readout)
        let label = attributed(
            readout.metric.shortTitle,
            font: MenuBarReadoutImage.valueFont(size: 8, weight: .semibold), color: color)
        let labelSize = label.size()
        let hasDirectionalValues = readout.secondaryValue != nil
        let labelWidth: CGFloat = hasDirectionalValues ? 14 : ceil(labelSize.width)
        let gap: CGFloat = hasDirectionalValues ? 5 : 4

        if let secondaryValue = readout.secondaryValue {
            let figureFont = MenuBarReadoutImage.valueFont(
                size: stackedFigureSize, weight: .bold)
            let arrowFont = MenuBarReadoutImage.valueFont(
                size: stackedFigureSize, weight: .medium)
            let primary = directionalAttributed(
                readout.value, figureFont: figureFont, arrowFont: arrowFont, color: color)
            let secondary = directionalAttributed(
                secondaryValue, figureFont: figureFont, arrowFont: arrowFont, color: color)
            let sample = directionalAttributed(
                "999M↓", figureFont: figureFont, arrowFont: arrowFont, color: color)
            let primarySize = primary.size()
            let secondarySize = secondary.size()
            let valuesWidth = ceil(
                max(primarySize.width, secondarySize.width, sample.size().width))
            let width = lead + labelWidth + gap + valuesWidth + 1

            return MenuBarReadoutImage.render(width: width, height: itemHeight) { size in
                drawSymbol(
                    readout.metric.symbolName,
                    in: NSRect(x: lead, y: (size.height - 13) / 2, width: 13, height: 13),
                    color: color, pointSize: 11)
                drawStackedLines(
                    top: primary, bottom: secondary, topSize: primarySize,
                    bottomSize: secondarySize,
                    topX: lead + labelWidth + gap + valuesWidth - primarySize.width,
                    bottomX: lead + labelWidth + gap + valuesWidth - secondarySize.width,
                    height: size.height)
            }
        }

        let valueFont = MenuBarReadoutImage.valueFont(size: 13 * 1.05, weight: .bold)
        let primary = attributed(readout.value, font: valueFont, color: color)
        let primarySize = primary.size()
        let valuesWidth = ceil(primarySize.width)
        let width = lead + labelWidth + gap + valuesWidth + 1

        return MenuBarReadoutImage.render(width: width, height: itemHeight) { size in
            label.draw(at: NSPoint(x: lead, y: (size.height - labelSize.height) / 2))
            primary.draw(
                at: NSPoint(
                    x: lead + labelWidth + gap,
                    y: (size.height - primarySize.height) / 2))
        }
    }

    private static func stripImage(readouts: [CombinedMenuBarReadout]) -> NSImage {
        let layouts = readouts.map { layout(for: $0) }
        let contentWidth =
            layouts.reduce(0) { $0 + $1.width }
            + stripSeparatorWidth * CGFloat(max(0, layouts.count - 1))
        let width = contentWidth

        return MenuBarReadoutImage.render(width: width, height: itemHeight) { size in
            var x: CGFloat = 0
            for (index, layout) in layouts.enumerated() {
                layout.draw(at: x, height: size.height)
                x += layout.width
                if index < layouts.count - 1 { x += stripSeparatorWidth }
            }
        }
    }

    final class CellLayout {
        let width: CGFloat
        let draw: (_ x: CGFloat, _ height: CGFloat) -> Void

        init(width: CGFloat, draw: @escaping (_ x: CGFloat, _ height: CGFloat) -> Void) {
            self.width = width
            self.draw = draw
        }

        func draw(at x: CGFloat, height: CGFloat) { draw(x, height) }
    }

    static func layout(for readout: CombinedMenuBarReadout) -> CellLayout {
        if let cached = layoutCache[readout.metric], cached.readout == readout {
            return cached.layout
        }
        let layout = makeLayout(for: readout)
        layoutCache[readout.metric] = (readout, layout)
        return layout
    }

    private static func makeLayout(for readout: CombinedMenuBarReadout) -> CellLayout {
        let color = NSColor.black
        let lead = leadingRoom(for: readout)
        if let secondary = readout.secondaryValue {
            let labelWidth: CGFloat = 14
            let figureFont = MenuBarReadoutImage.valueFont(
                size: stackedFigureSize, weight: .bold)
            let arrowFont = MenuBarReadoutImage.valueFont(
                size: stackedFigureSize, weight: .medium)
            let top = directionalAttributed(
                readout.value, figureFont: figureFont, arrowFont: arrowFont, color: color)
            let bottom = directionalAttributed(
                secondary, figureFont: figureFont, arrowFont: arrowFont, color: color)
            let sample = directionalAttributed(
                "999M↓", figureFont: figureFont, arrowFont: arrowFont, color: color)
            let topSize = top.size()
            let bottomSize = bottom.size()
            let figuresWidth = ceil(max(topSize.width, bottomSize.width, sample.size().width))
            let gap: CGFloat = 5
            let width = lead + labelWidth + gap + figuresWidth + 1
            return CellLayout(width: width) { x, height in
                drawSymbol(
                    readout.metric.symbolName,
                    in: NSRect(x: x + lead, y: (height - 13) / 2, width: 13, height: 13),
                    color: color, pointSize: 11)
                drawStackedLines(
                    top: top, bottom: bottom, topSize: topSize, bottomSize: bottomSize,
                    topX: x + lead + labelWidth + gap + figuresWidth - topSize.width,
                    bottomX: x + lead + labelWidth + gap + figuresWidth - bottomSize.width,
                    height: height)
            }
        }

        let label = attributed(
            readout.metric.shortTitle,
            font: MenuBarReadoutImage.valueFont(size: 7, weight: .semibold), color: color)
        // Larger value than the ↓/↑ figures, medium weight (not bold) so the
        // strip matches Disk/Network visually; label pins to the top.
        let font = MenuBarReadoutImage.valueFont(size: 12.5, weight: .medium)
        let compactValue =
            readout.value.hasSuffix("%") ? String(readout.value.dropLast()) : readout.value
        let value = attributed(compactValue, font: font, color: color)
        // Width-stability sample per unit family, so a cell never jitters as
        // digits change: percent readouts size against "100", temperature
        // against "100°", wattage against "199W", free space against "999G".
        let sampleText =
            readout.value.hasSuffix("%")
            ? "100"
            : readout.value.hasSuffix("°")
                ? "100°" : readout.metric == .freeSpace ? "999G" : "199W"
        let sample = attributed(sampleText, font: font, color: color)
        let labelSize = label.size()
        let valueSize = value.size()
        let contentWidth = ceil(max(valueSize.width, sample.size().width, labelSize.width)) + 1
        return CellLayout(width: lead + contentWidth) { x, height in
            label.draw(
                at: NSPoint(
                    x: x + lead + (contentWidth - labelSize.width) / 2,
                    y: height - labelSize.height + 1))
            value.draw(
                at: NSPoint(
                    x: x + lead + (contentWidth - valueSize.width) / 2,
                    y: 0))
        }
    }

    /// Two-line column with a shared midline: top row sits in the upper half,
    /// bottom row in the lower half. Used by both caption+value and ↓/↑ cells
    /// so Strip (and Focus dual) heights read as one band.
    private static func drawStackedLines(
        top: NSAttributedString, bottom: NSAttributedString,
        topSize: NSSize, bottomSize: NSSize,
        topX: CGFloat, bottomX: CGFloat, height: CGFloat
    ) {
        let rowH = height / 2
        top.draw(
            at: NSPoint(
                x: topX,
                y: rowH + max(0, (rowH - topSize.height) / 2)))
        bottom.draw(
            at: NSPoint(
                x: bottomX,
                y: max(0, (rowH - bottomSize.height) / 2)))
    }

    private static func attributed(
        _ text: String, font: NSFont, color: NSColor
    )
        -> NSAttributedString
    {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    private static func directionalAttributed(
        _ text: String, figureFont: NSFont, arrowFont: NSFont, color: NSColor
    ) -> NSAttributedString {
        guard let arrow = text.last else {
            return attributed(text, font: figureFont, color: color)
        }
        let result = NSMutableAttributedString(
            attributedString: attributed(
                String(text.dropLast()), font: figureFont, color: color))
        result.append(
            NSAttributedString(
                string: String(arrow),
                attributes: [.font: arrowFont, .foregroundColor: color]))
        return result
    }

    /// Configured SF Symbols by name and size. Looking a symbol up and
    /// applying its configuration was the single largest cost of rasterising
    /// the strip (about 1% of main-thread time on its own at 4 Hz).
    private static var symbolCache: [String: NSImage] = [:]

    private static func drawSymbol(
        _ name: String, in rect: NSRect, color: NSColor, pointSize: CGFloat
    ) {
        let key = "\(name)@\(pointSize)"
        let symbol: NSImage
        if let cached = symbolCache[key] {
            symbol = cached
        } else {
            guard
                let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
                let configured = base.withSymbolConfiguration(
                    .init(pointSize: pointSize, weight: .semibold))
            else { return }
            symbolCache[key] = configured
            symbol = configured
        }
        symbol.draw(in: rect)
        color.setFill()
        rect.fill(using: .sourceAtop)
    }

}
