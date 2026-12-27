import MacPerfMonitorCore
import SwiftUI

/// The Dashboard's headline cards: one for each part of the Mac. The memory
/// figures have their own row beside the pressure chart.
enum DashboardCards {
    /// Network and disk have no natural ceiling. Each keeps the one its range
    /// loaded with, and only grows for a new peak.
    struct Scale {
        var memory: ClosedRange<Double>
        var networkCeiling: Double
        var diskCeiling: Double
        var temperature: ClosedRange<Double>
    }

    struct Reading {
        var card: MetricCardData
        var column: LiveColumn
        var domain: ClosedRange<Double>
        var scale = 1.0
        var peak: String?
        var format: (Double) -> String
        var note: String?
    }

    /// Memory in use as Activity Monitor counts it: app, wired and compressed.
    /// Cached files are left out, because macOS gives them back on demand.
    static func usedMemory(_ system: SystemSample) -> UInt64 {
        system.appMemory + system.wired + system.compressed
    }

    static func readings(
        system: SystemSample?, cpu: CPUSample?,
        networkRates: (inBytesPerSec: Double, outBytesPerSec: Double)?,
        diskRates: (readBytesPerSec: Double, writeBytesPerSec: Double)?,
        window: SystemHistoryWindow, temperature: LiveColumn, scale: Scale
    ) -> [Reading] {
        let used = sum(window, [.appMemory, .wired, .compressed])
        let network = sum(window, [.networkInBytesPerSec, .networkOutBytesPerSec])
        let disk = sum(window, [.diskReadBytesPerSec, .diskWriteBytesPerSec])
        // A combined strip shares its chart's ceiling, unless both directions
        // together go past it.
        func domain(_ column: LiveColumn, _ ceiling: Double) -> ClosedRange<Double> {
            0...max(ceiling, LiveChartGeometry.binaryNiceCeiling(column.range?.max ?? 0))
        }
        let hasStored = window.values(.bucketDuration).contains { $0 > 0 }
        let derived =
            hasStored
            ? t(
                "Added from separately stored averages. Its historical highs and lows cannot be recovered from them."
            ) : nil
        let network0 = networkRates.map { $0.inBytesPerSec + $0.outBytesPerSec }
        let disk0 = diskRates.map { $0.readBytesPerSec + $0.writeBytesPerSec }
        return [
            Reading(
                card: MetricCardData(
                    label: "CPU",
                    value: (cpu?.totalUsage ?? system?.cpuLoad).map {
                        MetricUnit.percent.format($0 * 100)
                    }, tint: .green, unit: .percent,
                    help: "Share of every core in use. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "Total CPU is the share of all logical cores in use, from 0 to 100%. High use can be healthy during demanding work. A narrow range means steady demand; a wide range means bursts.",
                        calculation:
                            "CPU use comes from changes in the kernel's per-core time counters. Busy time includes user and system work. The timeline uses recorded samples; the Dashboard's current numeric readouts are smoothed and are not selected-range means."
                    )),
                column: LiveColumn(
                    window, .cpuLoad, peak: .cpuLoadPeak, minimum: .cpuLoadMinimum),
                domain: 0...100, scale: 100, format: MetricUnit.percent.format),
            Reading(
                card: MetricCardData(
                    label: "GPU",
                    value: system?.gpuUtilization.map(MetricUnit.percent.format)
                        ?? t("Unavailable"), tint: .teal, unit: .percent,
                    help: "How busy the GPU is. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "The share of time the GPU was busy, from 0 to 100%. Games, video, windows on screen and local AI models all use it. The same figure on a larger GPU is more work.",
                        calculation:
                            "The graphics driver reports device utilization. A gap means it gave no reading then, not that the GPU was idle."
                    )),
                column: LiveColumn(
                    window, .gpuUtilizationRecorded, peak: .gpuUtilizationRecordedPeak,
                    minimum: .gpuUtilizationRecordedMinimum, count: .gpuUtilizationRecordedCount),
                domain: 0...100, format: MetricUnit.percent.format),
            Reading(
                card: MetricCardData(
                    label: "Memory",
                    value: system.map { ByteFormat.string(usedMemory($0)) }, tint: .blue,
                    unit: .bytes,
                    help: "Memory in use, without cached files. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "Memory held by apps and macOS. Cached files are not counted, because macOS gives that space back when something needs it. A Mac can run well with most of its memory in use; the pressure chart below shows whether it is struggling.",
                        calculation:
                            "App, wired and compressed memory added together, which is close to Activity Monitor's Memory Used. The chart's top is the memory installed."
                    )),
                column: used, domain: scale.memory, format: MetricUnit.bytes.format,
                note: derived),
            Reading(
                card: MetricCardData(
                    label: "Network",
                    value: (network0
                        ?? system.map { $0.networkInBytesPerSec + $0.networkOutBytesPerSec })
                        .map { ByteFormat.rate($0) }, tint: .indigo, unit: .byteRate,
                    help: "Download and upload added together. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "Everything this Mac is sending and receiving. The Network chart below shows download and upload separately.",
                        calculation:
                            "Download plus upload in bytes per second, across physical network interfaces. The figure is smoothed; the chart shows recorded rates."
                    )),
                column: network, domain: domain(network, scale.networkCeiling),
                peak: peak(network, now: network0),
                format: MetricUnit.byteRate.format, note: derived),
            Reading(
                card: MetricCardData(
                    label: "Disk",
                    value: (disk0
                        ?? system.map { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec })
                        .map { ByteFormat.rate($0) }, tint: .purple, unit: .byteRate,
                    help: "Reading and writing added together. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "How much this Mac is reading from and writing to its disks. The Physical disk chart below shows the two separately.",
                        calculation:
                            "Read plus write in bytes per second, across real internal and external disks. Disk images are not counted. The figure is smoothed; the chart shows recorded rates."
                    )),
                column: disk, domain: domain(disk, scale.diskCeiling), peak: peak(disk, now: disk0),
                format: MetricUnit.byteRate.format, note: derived),
            Reading(
                card: MetricCardData(
                    label: "Temperature",
                    value: system?.cpuDieC.map { TemperatureFormat.string($0, fractionDigits: 0) }
                        ?? t("Unavailable"), tint: ThermalStyle.cpu, unit: .celsius,
                    help: "The hottest part of the CPU. Click for details.",
                    explanation: MetricExplanation(
                        meaning:
                            "The hottest CPU sensor. Apple silicon runs warm under load by design, so a high reading alone is not a fault. The line at the top of this page says when macOS reports that heat is a problem.",
                        calculation:
                            "The hottest valid CPU die sensor at each reading, about every five seconds. A gap means no sensor answered, not zero degrees."
                    )),
                column: temperature, domain: scale.temperature,
                format: { TemperatureFormat.label($0) }),
        ]
    }

    /// Columns added row by row. The parts' separate highs do not add up to the
    /// total's, so only a raw reading, which is its own high and low, has any.
    static func sum(
        _ window: SystemHistoryWindow, _ parts: [SystemHistoryWindow.Column]
    ) -> LiveColumn {
        let columns = parts.map { window.values($0) }
        let durations = window.values(.bucketDuration)
        let values = durations.indices.map { index in
            columns.reduce(0) { $0 + $1[index] }
        }
        // Without a stored row every reading is its own bound: the same array.
        let bounds =
            durations.contains { $0 > 0 }
            ? zip(values, durations).map { $1 == 0 ? $0 : .nan } : values
        return LiveColumn(
            times: window.timestamps, values: values[...], highs: bounds[...], lows: bounds[...],
            weights: window.values(.sampleCount), durations: durations)
    }

    /// The highest value, but only when every row's own high is known.
    private static func peak(_ column: LiveColumn, now: Double?) -> String? {
        guard let highs = column.highs, let first = highs.first, first.isFinite else { return nil }
        var top = first
        for value in highs {
            guard value.isFinite else { return nil }
            top = max(top, value)
        }
        // The figure can include a burst from before this window was opened.
        if let now, now > top { return nil }
        return t("peak %@", ByteFormat.rate(top))
    }
}
