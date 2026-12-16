import SwiftUI
import OWLCleanerKit

/// Big ring showing how full a drive is (the startup disk on the idle screen).
/// The arc is the used share, coloured by how full the drive is; the centre
/// reads what is still available.
struct CapacityRing: View {
    let volume: VolumeInfo
    var diameter: CGFloat = 220
    var lineWidth: CGFloat = 16

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { Theme.color(for: volume.level) }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: lineWidth)

            Circle()
                .trim(from: 0, to: max(0.004, volume.usedFraction))
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.35), radius: 6)

            VStack(spacing: 4) {
                Text(ByteFormat.string(volume.availableBytes))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                Text("available of \(ByteFormat.string(volume.totalBytes))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Label(volume.name, systemImage: volume.isInternal ? "internaldrive" : "externaldrive")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.top, 2)
            }
            .padding(lineWidth + 10)
        }
        .frame(width: diameter, height: diameter)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.6), value: volume.usedFraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(volume.name) storage")
        .accessibilityValue(CapacityText.spokenValue(volume))
    }
}

/// Compact capsule bar for a drive. With `reclaimableBytes`, the end of the
/// used part is drawn lighter: the space the current selection would free.
struct CapacityBar: View {
    let usedFraction: Double
    let usedAfterFraction: Double
    let level: CapacityLevel
    var height: CGFloat = 6

    init(volume: VolumeInfo, reclaimableBytes: Int64 = 0, height: CGFloat = 6) {
        self.usedFraction = volume.usedFraction
        self.usedAfterFraction = min(volume.usedFraction(afterFreeing: reclaimableBytes), volume.usedFraction)
        self.level = volume.level
        self.height = height
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { Theme.color(for: level) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let used = width * usedFraction
            let kept = width * usedAfterFraction
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.10))
                Rectangle().fill(tint).frame(width: kept)
                if used - kept > 0.5 {
                    Rectangle()
                        .fill(tint.opacity(0.35))
                        .frame(width: used - kept)
                        .offset(x: kept)
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: usedAfterFraction)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: usedFraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Storage used")
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        let now = "\(CapacityText.percent(usedFraction)) used"
        guard usedAfterFraction < usedFraction else { return now }
        return now + ", about \(CapacityText.percent(usedAfterFraction)) after cleaning"
    }
}

/// One sidebar row per drive: icon, name, bar and "X free of Y".
struct VolumeRow: View {
    let volume: VolumeInfo

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                .foregroundStyle(Theme.color(for: volume.level))
                .overlay(alignment: .bottomTrailing) {
                    if volume.isReadOnly {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.secondary)
                            .offset(x: 4, y: 3)
                    }
                }
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(volume.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                CapacityBar(volume: volume, height: 5)
                Text("\(ByteFormat.string(volume.availableBytes)) free of \(ByteFormat.string(volume.totalBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .help(CapacityText.tooltip(volume))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(volume.name + (volume.isReadOnly ? ", read-only" : ""))
        .accessibilityValue(CapacityText.spokenValue(volume))
    }
}

/// Shared wording for the capacity views.
enum CapacityText {
    static func percent(_ fraction: Double) -> String {
        "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }

    static func spokenValue(_ volume: VolumeInfo) -> String {
        "\(ByteFormat.string(volume.availableBytes)) available of \(ByteFormat.string(volume.totalBytes)), \(percent(volume.usedFraction)) used"
    }

    static func tooltip(_ volume: VolumeInfo) -> String {
        var lines = [
            "\(volume.name): \(ByteFormat.string(volume.usedBytes)) used of \(ByteFormat.string(volume.totalBytes)) (\(percent(volume.usedFraction)))",
            "\(ByteFormat.string(volume.availableBytes)) available",
        ]
        if volume.purgeableBytes > 0 {
            lines.append("Includes \(ByteFormat.string(volume.purgeableBytes)) of purgeable space macOS frees when needed")
        }
        if volume.isReadOnly { lines.append("Read-only") }
        switch volume.level {
        case .normal: break
        case .low: lines.append("Getting full")
        case .critical: lines.append("Almost full — macOS needs free space to run well")
        }
        return lines.joined(separator: "\n")
    }
}
