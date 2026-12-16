import Foundation
import Testing
@testable import OWLCleanerKit

@Suite("VolumeInspector — drive capacity")
struct VolumeInspectorTests {

    private func volume(_ name: String, mount: String, total: Int64, available: Int64,
                        free: Int64? = nil, startup: Bool = false) -> VolumeInfo {
        VolumeInfo(id: name, url: URL(fileURLWithPath: mount), name: name, totalBytes: total,
                   availableBytes: available, freeBytes: free ?? available,
                   isStartup: startup, isInternal: startup, isEjectable: !startup)
    }

    @Test("the startup disk is listed first with sane, consistent numbers")
    func realStartupDisk() throws {
        let volumes = VolumeInspector.mountedVolumes()
        let startup = try #require(volumes.first)
        #expect(startup.isStartup)
        #expect(startup.url.path == "/")
        #expect(startup.totalBytes > 0)
        #expect(startup.availableBytes <= startup.totalBytes)
        #expect(startup.freeBytes <= startup.availableBytes)
        #expect(startup.usedBytes + startup.availableBytes == startup.totalBytes)
        #expect(volumes.filter(\.isStartup).count == 1)
        #expect(Set(volumes.map(\.id)).count == volumes.count)   // no duplicates
        #expect(!volumes.contains { $0.url.path.hasPrefix("/Library/Developer/CoreSimulator") })
    }

    @Test("used fraction, purgeable and level are derived from capacity")
    func derivedValues() {
        let v = volume("Disk", mount: "/", total: 1000, available: 150, free: 100, startup: true)
        #expect(v.usedBytes == 850)
        #expect(v.purgeableBytes == 50)
        #expect(abs(v.usedFraction - 0.85) < 0.0001)
        #expect(v.level == .low)
    }

    @Test("capacity level thresholds: <80% normal, 80–90% low, ≥90% critical")
    func levels() {
        #expect(CapacityLevel.forUsedFraction(0.0) == .normal)
        #expect(CapacityLevel.forUsedFraction(0.799) == .normal)
        #expect(CapacityLevel.forUsedFraction(0.80) == .low)
        #expect(CapacityLevel.forUsedFraction(0.899) == .low)
        #expect(CapacityLevel.forUsedFraction(0.90) == .critical)
        #expect(CapacityLevel.forUsedFraction(1.0) == .critical)
    }

    @Test("projected usage after freeing bytes is clamped and never negative")
    func afterFreeing() {
        let v = volume("Disk", mount: "/", total: 1000, available: 100, startup: true)
        #expect(abs(v.usedFraction(afterFreeing: 300) - 0.6) < 0.0001)
        #expect(v.usedFraction(afterFreeing: 5_000) == 0)
        #expect(abs(v.usedFraction(afterFreeing: -10) - 0.9) < 0.0001)
    }

    @Test("a zero-capacity volume reports 0% used instead of dividing by zero")
    func zeroCapacity() {
        let v = volume("Empty", mount: "/Volumes/Empty", total: 0, available: 0)
        #expect(v.usedFraction == 0)
        #expect(v.level == .normal)
    }

    @Test("inconsistent inputs are clamped (available never exceeds total)")
    func clamps() {
        let v = volume("Odd", mount: "/Volumes/Odd", total: 100, available: 500, free: -3)
        #expect(v.availableBytes == 100)
        #expect(v.freeBytes == 0)
        #expect(v.usedBytes == 0)
    }

    @Test("an item maps to the deepest volume containing it, else the startup disk")
    func volumeContaining() {
        let startup = volume("Macintosh HD", mount: "/", total: 10, available: 5, startup: true)
        let ext = volume("Backup", mount: "/Volumes/Backup", total: 10, available: 5)
        let all = [startup, ext]

        let onExt = URL(fileURLWithPath: "/Volumes/Backup/.Trashes/501/old.zip")
        let inHome = URL(fileURLWithPath: "/Users/me/Library/Caches/App")
        let lookalike = URL(fileURLWithPath: "/Volumes/BackupOld/file")   // not a prefix match

        #expect(VolumeInspector.volume(containing: onExt, in: all)?.id == "Backup")
        #expect(VolumeInspector.volume(containing: inHome, in: all)?.id == "Macintosh HD")
        #expect(VolumeInspector.volume(containing: lookalike, in: all)?.id == "Macintosh HD")
    }
}
