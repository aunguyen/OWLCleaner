import Foundation
import Testing
@testable import OWLCleanerKit

@Suite("Warnings — item model, selection gate, trash accounting")
struct WarningModelTests {

    private let caution = ItemWarning(kind: .inUse, severity: .caution, message: "Used 2 minutes ago")
    private let danger = ItemWarning(kind: .userContent, severity: .danger, message: "Contains documents")

    private func item(_ name: String, warnings: [ItemWarning] = [], mode: RemovalMode = .delete) -> CleanupItem {
        CleanupItem(url: URL(fileURLWithPath: "/tmp/x/\(name)"), sizeBytes: 100, categoryID: "c",
                    moduleID: "m", removalMode: mode, defaultSelected: true, warnings: warnings)
    }

    @Test("a flagged item can never be default-selected, even if the module asks")
    func flaggedNeverDefaultSelected() {
        #expect(item("a").defaultSelected)
        #expect(!item("b", warnings: [caution]).defaultSelected)
        #expect(!item("c", warnings: [danger]).defaultSelected)
    }

    @Test("highest severity picks danger over caution; unflagged has none")
    func severity() {
        #expect(item("a").highestSeverity == nil)
        #expect(!item("a").isFlagged)
        #expect(item("b", warnings: [caution]).highestSeverity == .caution)
        #expect(item("c", warnings: [caution, danger]).highestSeverity == .danger)
    }

    @Test("selection gate: safe items pass straight through, flagged ones are held back")
    func gate() {
        let safe1 = item("safe1"), safe2 = item("safe2")
        let flagged = item("flagged", warnings: [danger])
        let already = item("already", warnings: [caution])

        let split = SelectionGate.partition([safe1, flagged, safe2, already], selected: [already.id])

        #expect(split.safe.map(\.id) == [safe1.id, safe2.id])
        #expect(split.flagged.map(\.id) == [flagged.id])   // already-selected is not re-asked
    }

    @Test("cleaner reports trashed items separately from deleted ones")
    func trashAccounting() {
        let box = TempSandbox()
        let root = box.makeDir("root")
        let deleted = box.makeFile("root/cache.bin", bytes: 100)
        let trashed = box.makeFile("root/doc.pdf", bytes: 300)
        let spy = SpyRemover()
        let cleaner = Cleaner(safetyGuard: SafetyGuard(safeRoots: [root], denylist: []), remover: spy)

        let outcome = cleaner.clean([
            CleanupItem(url: deleted, sizeBytes: 100, categoryID: "c", moduleID: "m", removalMode: .delete),
            CleanupItem(url: trashed, sizeBytes: 300, categoryID: "c", moduleID: "m", removalMode: .trash),
        ], dryRun: false)

        #expect(outcome.removedCount == 2)
        #expect(outcome.freedBytes == 400)
        #expect(outcome.trashedCount == 1)
        #expect(outcome.trashedBytes == 300)
        #expect(outcome.deletedBytes == 100)
    }
}
