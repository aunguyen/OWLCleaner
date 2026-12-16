import Foundation

/// Computes on-disk *allocated* size (blocks actually consumed, not logical
/// length), without following symlinks.
///
/// Implemented on top of the single-pass `ItemProfiler` walk (with name
/// classification off), so sizing and risk profiling can never disagree.
public struct DiskSizer: Sendable {
    public init() {}

    public func allocatedSize(of url: URL) -> Int64 {
        ItemProfiler.profile(of: url, inspectsContents: false).allocatedBytes
    }
}
