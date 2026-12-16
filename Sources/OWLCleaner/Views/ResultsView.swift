import SwiftUI
import OWLCleanerKit

struct ResultsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirming = false

    private var visibleResults: [ModuleScanResult] {
        switch model.selectedSidebar {
        case .smart: return model.results
        case .module(let id): return model.results.filter { $0.moduleID == id }
        }
    }

    private var title: String {
        switch model.selectedSidebar {
        case .smart: return "Smart Scan"
        case .module(let id): return model.module(id: id)?.title ?? "Cleanup"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.phase == .finished, let outcome = model.lastOutcome {
                CompletionBanner(outcome: outcome, dryRun: model.dryRun)
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
            }
            Divider().padding(.top, 16)
            content
        }
        .confirmationDialog(
            "Clean \(Plural.count(model.selectedItems.count, "item"))?",
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button("Clean \(ByteFormat.string(model.totalSelectedBytes))", role: .destructive) {
                Task { await model.clean() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmationMessage)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                Text(subtitle)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                if let disk = model.startupVolume {
                    StartupDiskEstimate(disk: disk, reclaimable: model.estimatedReclaimableBytes(on: disk))
                        .padding(.top, 4)
                }
            }
            Spacer()
            cleanButton
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
    }

    private var subtitle: String {
        let selected = model.selectedItems.count
        let total = model.allItems.count
        return "\(ByteFormat.string(model.totalSelectedBytes)) selected · \(selected) of \(total) items"
    }

    private var cleanButton: some View {
        Button {
            if model.dryRun { Task { await model.clean() } } else { confirming = true }
        } label: {
            HStack(spacing: 8) {
                if model.phase == .cleaning {
                    ProgressView().controlSize(.small)
                }
                Text(model.dryRun ? "Clean (Dry Run)" : "Clean")
                    .fontWeight(.semibold)
            }
            .frame(minWidth: 130, minHeight: 26)
        }
        .buttonStyle(.borderedProminent)
        .tint(model.dryRun ? Theme.accentWarm : Theme.accent)
        .controlSize(.large)
        .disabled(model.totalSelectedBytes == 0 || model.phase == .cleaning)
    }

    private var confirmationMessage: String {
        var text = "Permanently deletes the selected caches, logs and temporary files; apps rebuild them as needed. "
            + "Large & Old files go to the Trash instead. Quit apps you're actively using for a clean result."
        let flagged = model.selectedFlaggedItems
        if !flagged.isEmpty {
            let names = flagged.prefix(3).map(\.displayName).joined(separator: ", ")
            let more = flagged.count > 3 ? ", …" : ""
            text += "\n\nIncludes \(Plural.count(flagged.count, "flagged item")) you chose (\(names)\(more)). "
                + "Items with serious warnings go to the Trash instead of being deleted."
        }
        return text
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if model.allItems.isEmpty {
            allClean
        } else {
            List {
                ForEach(visibleResults, id: \.moduleID) { result in
                    ModuleSection(result: result)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .disabled(model.phase == .cleaning)
        }
    }

    private var allClean: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 60))
                .foregroundStyle(Theme.accent)
            Text("You're all clean")
                .font(.title.weight(.semibold))
            Text("No junk found in the scanned locations.")
                .foregroundStyle(.secondary)
            Button("Scan again") { Task { await model.scan() } }
                .buttonStyle(.bordered)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Startup disk estimate

/// "Macintosh HD · 402 GB available → ≈ 415 GB after cleaning (estimate)"
/// with a bar whose lighter tail is what the selection would free.
private struct StartupDiskEstimate: View {
    let disk: VolumeInfo
    let reclaimable: Int64

    private var afterBytes: Int64 { min(disk.availableBytes + reclaimable, disk.totalBytes) }

    var body: some View {
        HStack(spacing: 10) {
            CapacityBar(volume: disk, reclaimableBytes: reclaimable, height: 6)
                .frame(width: 180)
            Text(label)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.numericText())
        }
        .help("Estimate: counts selected items that are deleted. Items moved to the Trash free space only "
              + "once the Trash is emptied, and APFS snapshots or open files can keep some space in use.")
    }

    private var label: String {
        let now = "\(disk.name) · \(ByteFormat.string(disk.availableBytes)) available"
        guard reclaimable > 0 else { return now }
        return now + " → ≈ \(ByteFormat.string(afterBytes)) after cleaning (estimate)"
    }
}

// MARK: - Module section

private struct ModuleSection: View {
    @Environment(AppModel.self) private var model
    let result: ModuleScanResult

    private var module: (any CleanupModule)? { model.module(id: result.moduleID) }

    private var groups: [(category: CleanupCategory, items: [CleanupItem])] {
        guard let module else { return [] }
        let byCat = Dictionary(grouping: result.items, by: \.categoryID)
        return module.categories.compactMap { cat in
            guard let items = byCat[cat.id], !items.isEmpty else { return nil }
            return (cat, items.sorted { $0.sizeBytes > $1.sizeBytes })
        }
    }

    private var flagged: [CleanupItem] { result.items.filter(\.isFlagged) }

    var body: some View {
        Section {
            ForEach(groups, id: \.category.id) { group in
                CategoryRows(category: group.category, items: group.items)
            }
            if result.skipped.contains(where: { $0.reason == .needsElevatedAccess }) {
                Label("Some system items need elevated access and were skipped.",
                      systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Label(module?.title ?? result.moduleID, systemImage: module?.systemImage ?? "folder")
                    .font(.headline)
                if !flagged.isEmpty {
                    let severity = flagged.compactMap(\.highestSeverity).max() ?? .caution
                    Label("\(flagged.count) need review", systemImage: Theme.symbol(for: severity))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.color(for: severity))
                        .help("These items carry warnings, so they are not selected for you. "
                              + "Hover an item to see why.")
                }
                Spacer()
                Text(ByteFormat.string(result.totalBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct CategoryRows: View {
    @Environment(AppModel.self) private var model
    let category: CleanupCategory
    let items: [CleanupItem]

    var body: some View {
        let selectedCount = items.filter(model.isSelected).count
        let flaggedCount = items.filter(\.isFlagged).count
        HStack(spacing: 8) {
            ModelCheckbox(
                state: ModelCheckbox.State(selected: selectedCount, of: items.count),
                accessibilityLabel: category.title,
                action: toggleGroup
            )
            .fixedSize()
            HStack {
                Image(systemName: category.systemImage).foregroundStyle(Theme.accent).frame(width: 18)
                Text(category.title).fontWeight(.medium)
                if flaggedCount > 0 {
                    Text("\(flaggedCount) flagged")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(ByteFormat.string(items.reduce(0) { $0 + $1.sizeBytes }))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleGroup)
        }

        ForEach(items) { item in
            ItemRow(item: item)
                .padding(.leading, 26)
        }
    }

    /// All or some selected → deselect the group. None → ask to select it:
    /// plain items select at once, flagged ones go through the warning alert.
    private func toggleGroup() {
        if items.contains(where: model.isSelected) {
            model.deselect(items)
        } else {
            model.requestSelection(items)
        }
    }
}

// MARK: - Completion banner

private struct CompletionBanner: View {
    @Environment(AppModel.self) private var model
    let outcome: CleanOutcome
    let dryRun: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: dryRun ? "eye" : "checkmark.circle.fill")
                .font(.title)
                .foregroundStyle(dryRun ? Theme.accentWarm : Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.headline)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Scan again") { Task { await model.scan() } }
                .buttonStyle(.bordered)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    /// "Freed" counts only what was deleted; Trash moves free nothing yet.
    private var headline: String {
        let deleted = ByteFormat.string(outcome.deletedBytes)
        if outcome.deletedBytes == 0, outcome.trashedCount > 0 {
            return dryRun
                ? "Dry run: would move \(ByteFormat.string(outcome.trashedBytes)) to the Trash"
                : "Moved \(ByteFormat.string(outcome.trashedBytes)) to the Trash"
        }
        return dryRun ? "Dry run: would free \(deleted)" : "Freed \(deleted)"
    }

    private var detail: String {
        var parts = [Plural.count(outcome.removedCount, "item")]
        if outcome.trashedCount > 0 {
            let trashed = "\(outcome.trashedCount) \(dryRun ? "would move" : "moved") to Trash "
                + "(\(ByteFormat.string(outcome.trashedBytes))) — recoverable"
            parts.append(trashed)
        }
        if !outcome.heldBack.isEmpty {
            parts.append("\(outcome.heldBack.count) skipped — changed since the scan, rescan to review")
        }
        if !outcome.failures.isEmpty {
            parts.append("\(outcome.failures.count) could not be removed")
        }
        return parts.joined(separator: " · ")
    }
}
