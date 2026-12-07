// SPDX-License-Identifier: MIT
import AppKit
import MacPerfMonitorCore
import SwiftUI

/// What the Dock icon shows: the app's own icon, or a live trend of one metric.
enum DockTileMetric: String, CaseIterable, Identifiable {
    case appIcon
    case load
    case cpu
    case memory
    case gpu
    case energy
    case network
    case disk

    static let defaultsKey = "dockTileMetric"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appIcon: return t("Application Icon")
        case .load: return t("Load Average")
        case .cpu: return "CPU"
        case .memory: return t("Memory")
        case .gpu: return "GPU"
        case .energy: return t("Power Draw")
        case .network: return t("Network")
        case .disk: return t("Disk")
        }
    }

    var symbolName: String {
        switch self {
        case .appIcon: return "app"
        case .load: return "gauge.with.dots.needle.67percent"
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .gpu: return "display"
        case .energy: return "bolt.fill"
        case .network: return "network"
        case .disk: return "internaldrive"
        }
    }

    var showsTrend: Bool { self != .appIcon }

    static func current(_ defaults: UserDefaults = .standard) -> DockTileMetric {
        defaults.string(forKey: defaultsKey).flatMap(DockTileMetric.init(rawValue:)) ?? .appIcon
    }
}

/// How much history the Dock trend spans.
enum DockTileRange: Int, CaseIterable, Identifiable {
    case two = 2
    case five = 5
    case ten = 10
    case fifteen = 15

    static let defaultsKey = "dockTileRangeMinutes"

    var id: Int { rawValue }
    var minutes: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue * 60) }

    var title: String { t("%lld min", rawValue) }

    static func current(_ defaults: UserDefaults = .standard) -> DockTileRange {
        DockTileRange(rawValue: defaults.integer(forKey: defaultsKey)) ?? .five
    }
}

/// How big the Dock trend draws. Standard keeps the margin every app icon
/// has, so the tile sits in line with its neighbours; Large is the size of
/// Activity Monitor's Dock views, nearly filling the tile, with text that
/// reads at a small Dock size. The Dock tile always draws Large; Standard is
/// kept in the renderer for a later size option.
enum DockTileSize: String, CaseIterable, Identifiable {
    case standard
    case large

    var id: String { rawValue }

    /// The plate's frame on the 128 point canvas. Standard follows Apple's
    /// icon grid, an 824 unit body on a 1024 unit canvas.
    var plate: CGRect {
        switch self {
        case .standard: return CGRect(x: 12.5, y: 11.5, width: 103, height: 103)
        // Activity Monitor's Dock views cover about 118 points, centred: the
        // Dock draws the running indicator just under the tile, and a plate
        // that reaches the canvas edge sits on top of it.
        case .large: return CGRect(x: 5, y: 5, width: 118, height: 118)
        }
    }

    /// Apple's icon corner is about 22.5% of the body's width.
    var cornerRadius: CGFloat { self == .standard ? 23 : 26.5 }
    /// Standard draws the soft shadow app icons carry in their margin. Large
    /// keeps only a thin clear band, like Activity Monitor's views, and no
    /// shadow.
    var hasShadow: Bool { self == .standard }
    /// Text size relative to Standard.
    var textScale: CGFloat { self == .standard ? 1 : 1.5 }
    /// Caption margin from the plate's sides.
    var inset: CGFloat { 11 }
}

// MARK: - Buckets

/// Averages samples into fixed time slots for the Dock trend.
///
/// Slots are aligned to absolute time, not to the moment of drawing, so a
/// slot's average never changes once the slot has ended. The trend only shows
/// completed slots, which means it has to be redrawn only when a new slot
/// completes: every 2 seconds on a two-minute range and every 7.5 seconds on
/// fifteen minutes, rather than on every sample.
enum DockTileBuckets {
    /// The most points the trend draws: about one per pixel column of the
    /// plot at the Dock's usual sizes, so a longer range does not cost more to
    /// draw.
    static let maximumCount = 120
    /// The shortest slot. Each completed slot redraws the Dock tile, so this
    /// keeps a short range from redrawing every second for detail the tile is
    /// too small to show. It is also at least the sampler's 1 second heartbeat,
    /// so no slot is mostly empty.
    static let minimumWidth: TimeInterval = 2
    /// Empty slots joined over rather than drawn as a gap. Sampler jitter can
    /// leave a one-second slot empty, and that is not a hole in the history.
    static let bridgedGap = 3

    static func count(for range: DockTileRange) -> Int {
        min(maximumCount, Int(range.seconds / minimumWidth))
    }

    static func width(for range: DockTileRange) -> TimeInterval {
        range.seconds / TimeInterval(count(for: range))
    }

    /// The slot `date` falls in.
    static func index(of date: Date, width: TimeInterval) -> Int {
        Int(floor(date.timeIntervalSince1970 / width))
    }

    /// When the slot holding `now` ends, which is when the trend next changes.
    static func nextBoundary(after now: Date, range: DockTileRange) -> Date {
        let width = width(for: range)
        return Date(
            timeIntervalSince1970: TimeInterval(index(of: now, width: width) + 1) * width)
    }

    /// The mean of each channel in each completed slot of `range` before the
    /// slot holding `now`, oldest first. A slot with no samples is nil, so a
    /// gap in the history draws as a gap. A non-finite value is left out of
    /// its channel's mean rather than counted as zero.
    static func average(
        _ samples: [(date: Date, values: [Double])], channels: Int, now: Date,
        range: DockTileRange
    ) -> [[Double?]] {
        let count = count(for: range)
        let width = width(for: range)
        let first = index(of: now, width: width) - count
        var sums = Array(repeating: Array(repeating: 0.0, count: count), count: channels)
        var counts = Array(repeating: Array(repeating: 0, count: count), count: channels)
        for sample in samples {
            let slot = index(of: sample.date, width: width) - first
            guard slot >= 0, slot < count else { continue }
            for channel in 0..<min(channels, sample.values.count) {
                let value = sample.values[channel]
                guard value.isFinite else { continue }
                sums[channel][slot] += value
                counts[channel][slot] += 1
            }
        }
        return (0..<channels).map { channel in
            (0..<count).map { slot in
                let samples = counts[channel][slot]
                return samples > 0 ? sums[channel][slot] / Double(samples) : nil
            }
        }
    }
}
