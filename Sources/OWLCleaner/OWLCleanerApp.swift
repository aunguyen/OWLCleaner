import SwiftUI
import Foundation
import Dispatch
import OWLCleanerKit

@main
struct OWLCleanerApp: App {
    @State private var model = AppModel()

    init() {
        // Headless self-test: drive the real AppModel pipeline (scan → dry-run
        // clean) without showing the UI. Verifies model integration + that real
        // locations resolve. DRY-RUN ONLY — never deletes the user's files.
        if ProcessInfo.processInfo.environment["OWL_SELFTEST"] != nil {
            runSelfTestAndExit()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .frame(minWidth: 880, minHeight: 580)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About OWLCleaner") {}
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

/// Drives the real AppModel pipeline once and exits. Blocks the main thread on
/// the run loop so the @MainActor async work is serviced; the scene never shows.
private func runSelfTestAndExit() -> Never {
    print("OWLCleaner self-test — scanning real user-reachable locations (dry-run only)…")

    // Watchdog so the process never hangs.
    Task.detached {
        try? await Task.sleep(for: .seconds(60))
        print("SELFTEST TIMEOUT"); exit(2)
    }

    let verbose = ProcessInfo.processInfo.environment["OWL_SELFTEST"] == "list"

    Task { @MainActor in
        let model = AppModel()

        await model.refreshVolumes()
        print("  volumes (\(model.volumes.count)):")
        for volume in model.volumes {
            var flags: [String] = [volume.level.rawValue]
            if volume.isStartup { flags.append("startup") }
            if !volume.isInternal { flags.append("external") }
            if volume.isReadOnly { flags.append("read-only") }
            print("    \(volume.name) at \(volume.url.path): \(ByteFormat.string(volume.availableBytes)) available "
                  + "(\(ByteFormat.string(volume.purgeableBytes)) purgeable) of \(ByteFormat.string(volume.totalBytes)), "
                  + "\(CapacityText.percent(volume.usedFraction)) used [\(flags.joined(separator: ", "))]")
        }
        print("  running apps in scan context: \(model.scanContext().runningApps.count)")

        await model.scan()
        print("  scan: \(ByteFormat.string(model.totalFoundBytes)) across \(model.allItems.count) items, \(model.modules.count) modules")
        let flagged = model.allItems.filter(\.isFlagged)
        print("  flagged: \(flagged.count) (\(flagged.filter { $0.highestSeverity == .danger }.count) danger), "
              + "auto-selected: \(model.selectedItems.count)")

        if verbose {
            for result in model.results {
                let module = model.module(id: result.moduleID)
                let items = result.items.sorted(by: { $0.sizeBytes > $1.sizeBytes })
                let counts = Dictionary(grouping: items, by: selfTestTag).mapValues(\.count)
                let summary = ["[auto]", "[opt-in]", "[caution]", "[DANGER]"]
                    .map { "\($0) \(counts[$0] ?? 0)" }.joined(separator: "  ")
                print("\n### \(module?.title ?? result.moduleID) — \(ByteFormat.string(result.totalBytes)), \(result.items.count) items, \(result.skipped.count) skipped")
                print("    \(summary)")
                let top = Array(items.prefix(20))
                let topIDs = Set(top.map(\.id))
                // Every flagged item is listed, even below the top 20 by size.
                let extraFlagged = items.filter { $0.isFlagged && !topIDs.contains($0.id) }
                for item in top { printSelfTestItem(item) }
                if !extraFlagged.isEmpty {
                    print("    … other flagged items:")
                    for item in extraFlagged { printSelfTestItem(item) }
                }
            }
            exit(0)
        }

        model.dryRun = true
        await model.clean()
        if let outcome = model.lastOutcome {
            print("  dry-run clean: would free \(ByteFormat.string(outcome.deletedBytes)) across \(outcome.removedCount) items, "
                  + "\(outcome.trashedCount) to Trash (\(ByteFormat.string(outcome.trashedBytes))), \(outcome.failures.count) blocked, "
                  + "\(outcome.heldBack.count) held back (changed since scan)")
            for held in outcome.heldBack {
                print("    held back: \(held.url.path) — \(held.reason)")
            }
        }

        let ok = model.allItems.count > 0 && model.totalFoundBytes > 0
        print(ok ? "SELFTEST OK — AppModel pipeline runs end to end" : "SELFTEST EMPTY — scan produced no items (suspicious)")
        exit(ok ? 0 : 1)
    }

    // Service the main queue (where the @MainActor task runs) until it exit()s.
    dispatchMain()
}

/// Self-test tag: how the UI would treat the item.
@MainActor
private func selfTestTag(_ item: CleanupItem) -> String {
    switch item.highestSeverity {
    case .danger: return "[DANGER]"
    case .caution: return "[caution]"
    case nil: return item.defaultSelected ? "[auto]" : "[opt-in]"
    }
}

@MainActor
private func printSelfTestItem(_ item: CleanupItem) {
    let tag = selfTestTag(item).padding(toLength: 10, withPad: " ", startingAt: 0)
    let size = ByteFormat.string(item.sizeBytes)
    let paddedSize = String(repeating: " ", count: max(0, 10 - size.count)) + size
    let note = item.note.map { "  — \($0)" } ?? ""
    let mode = item.removalMode == .trash ? "  → Trash" : ""
    print("  \(tag)\(paddedSize)  \(item.url.lastPathComponent)\(note)\(mode)")
    for warning in item.orderedWarnings {
        let label = warning.severity == .danger ? "DANGER " : "caution"
        print("              ! \(label) \(warning.kind.rawValue): \(warning.message)")
    }
}
