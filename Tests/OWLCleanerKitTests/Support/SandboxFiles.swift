import Darwin
import Foundation
import os

extension TempSandbox {

    /// Set a sandbox entry's access and modification dates (whole seconds),
    /// without following a symlink. Never sleeps: tests move dates instead.
    func setDates(_ relativePath: String, accessed: Date, modified: Date) {
        let path = url(relativePath).path
        var times = [
            timeval(tv_sec: Int(accessed.timeIntervalSince1970), tv_usec: 0),
            timeval(tv_sec: Int(modified.timeIntervalSince1970), tv_usec: 0),
        ]
        _ = path.withCString { lutimes($0, &times) }
    }

    /// Set the dates of every entry under (and including) `relativePath`.
    func setDatesRecursively(_ relativePath: String, accessed: Date, modified: Date) {
        let base = url(relativePath)
        let fm = FileManager.default
        var paths = [relativePath]
        if let enumerator = fm.enumerator(atPath: base.path) {
            while let child = enumerator.nextObject() as? String {
                paths.append(relativePath + "/" + child)
            }
        }
        // Deepest first so nothing we touch later bumps a parent's dates.
        for path in paths.sorted(by: { $0.count > $1.count }) {
            setDates(path, accessed: accessed, modified: modified)
        }
    }

    /// Create a named pipe (FIFO) — a special file, like a live IPC endpoint.
    @discardableResult
    func makeFIFO(_ relativePath: String) -> URL {
        let target = url(relativePath)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        _ = target.path.withCString { mkfifo($0, 0o600) }
        return target
    }
}

/// `date` truncated to whole seconds (what the dates set above can store).
func wholeSeconds(_ date: Date) -> Date {
    Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
}

/// Collects progress callbacks from any thread.
final class ProgressRecorder: Sendable {
    private let values = OSAllocatedUnfairLock<[Double]>(initialState: [])
    var recorded: [Double] { values.withLock { $0 } }
    var callback: @Sendable (Double) -> Void {
        { [values] value in values.withLock { $0.append(value) } }
    }
}
