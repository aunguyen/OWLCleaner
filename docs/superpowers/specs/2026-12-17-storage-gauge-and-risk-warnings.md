# OWLCleaner — Storage gauges, safer auto-selection, warnings before selecting

**Date:** 2026-12-17
**Status:** Approved for implementation
**Builds on:** [`2026-06-17-owlcleaner-design.md`](2026-06-17-owlcleaner-design.md)

## 1. Goals

1. **Drive capacity gauges.** Show how full every mounted local drive is: a ring for the
   startup disk, a compact bar per drive in the sidebar, and an *estimated* "after
   cleaning" projection while reviewing results.
2. **Never auto-clean anything that could harm the Mac or break something.** Any item
   that might be in use, belongs to a running app, is managed by macOS, is shared by
   all users, or might hold irreplaceable data is **flagged** and therefore opt-in.
3. **Warn before selecting a suspicious item.** Checking a flagged item shows its
   reasons and asks for confirmation; the final Clean confirmation lists flagged
   items again. Danger-level items the user still chooses are **moved to the Trash**
   (recoverable) instead of being deleted.
4. **Faster, single-pass scanning.** Size and inspect each item in one directory walk,
   and process top-level items in parallel.

## 2. Evidence from a real scan (2026-12-17, author's Mac)

The previous rules auto-selected all of these:

| Item | What it really was | Should be |
|------|--------------------|-----------|
| `~/Library/Caches/build-cli` (58 GB) | A CLI's live build dirs, written minutes earlier, plus `archives/…-uncommitted-20261217.patch` and git `.bundle` files | **danger**: contains user work (patch, git bundle); also **in use** |
| 17 of 100 `~/Library/Caches` items | Modified within the last hour: the running browser, Claude Code, CloudKit, HomeKit, remindd, Zoom, SwiftPM | **caution**: in use right now |
| `$TMPDIR/instruments*.ktrace` (1–2.6 GB) | Instruments recordings from yesterday | **caution** while Instruments runs or within the 3-day temp idle window |
| `$TMPDIR/*-IBTOOLD-*` | Live named pipes (0 bytes, already skipped) | never offered |

Expected after this change: `build-cli` is flagged (citing the `.patch`/`.bundle`), idle
ordinary caches (e.g. `clang` module cache when idle, old browser caches of apps that
are not running) stay auto-selected. **If most items become opt-in, the rules are too
broad.**

## 3. Shared contract (already in the tree — do not change signatures)

`Sources/OWLCleanerKit/Models.swift`
- `ItemWarning { kind: Kind, severity: Severity (.caution < .danger), message }`
- `CleanupItem.warnings: [ItemWarning]`, `isFlagged`, `highestSeverity`.
  **Invariant (enforced in `init`)**: `defaultSelected == false` whenever `warnings` is non-empty.
- `CleanOutcome.trashedCount`, `trashedBytes`, `deletedBytes` (Cleaner fills them).
- `RunningApp { bundleID, name }`, `ScanContext { now, runningApps }`.
- `CleanupModule.scan(context:progress:)` is the requirement; `scan(progress:)` is a
  convenience that passes `ScanContext()`.
- `SelectionGate.partition(items, selected:) -> (safe, flagged)` (unselected items only).

`Sources/OWLCleanerKit/DirectoryJunkScanner.swift`
- `ScanRoot(url:categoryID:policy:)` with `RootPolicy`:
  `ownerBundleIDPrefixes`, `matchItemsToRunningApps`, `activityWindow`,
  `recentlyAddedWindow`, `isMacOSManaged`, `isSharedSystemWide`, `inspectsContents`.
  `RootPolicy.none` adds no location rules (content checks still run).

`Sources/OWLCleanerKit/VolumeInspector.swift` (done, tested)
- `VolumeInfo` (total / available incl. purgeable / free / used / `usedFraction` /
  `level` / `usedFraction(afterFreeing:)`), `CapacityLevel` (.normal < 80% ≤ .low < 90% ≤ .critical),
  `VolumeInspector.mountedVolumes()` (startup first), `VolumeInspector.volume(containing:in:)`.

New public API may be **added**; existing public signatures must not change.

## 4. Risk rules (Kit)

### 4.1 One walk per top-level item

Replace the size-only walk with a profile walk (keep `DiskSizer.allocatedSize(of:)`
working, implemented on top of it). Prefetch resource keys; **never read file contents**.
Collect, per top-level item:

- allocated bytes (same semantics as today: allocated size, symlinks not followed, counted 0)
- `lastUsed`: newest of — content-modification date of the item and every descendant
  (files *and* directories), and content-access date of regular files only (reading a
  directory updates its own atime, so directory atimes are ignored)
- `addedToDirectoryDate` of the top-level item (when it entered its parent, e.g. the Trash)
- count of special files (sockets, named pipes, char/block devices) via `fileResourceType`
- content findings, each with a count and **one example relative path** for the message:
  - **userContent**: documents `pdf doc docx xls xlsx ppt pptx pages numbers key rtf rtfd odt ods odp`,
    creative `psd ai indd sketch fig xd afdesign afphoto afpub procreate`,
    work products `patch diff`, `xcarchive` (directory), git bundles (*regular file* `*.bundle`;
    a `.bundle` *directory* is a code bundle, not user content), raw photos `dng cr2 cr3 nef arw raf orf`,
    `mov`, project/library packages `fcpbundle logicx band photoslibrary`
  - **credentials**: `keychain keychain-db p12 pfx kdbx opvault agilekeychain 1pif ovpn`,
    names `id_rsa id_ed25519 id_ecdsa wallet.dat`
  - **diskImage** (VMs / sparse images only — plain `dmg iso img` are ordinary
    downloads, e.g. the Homebrew cache, and are **not** flagged):
    `vmdk vdi qcow2 vhd vhdx hdd sparseimage sparsebundle utm vmwarevm pvm`
  - **unsavedWork**: a directory named `TemporaryItems`, or any name containing
    `(A Document Being Saved By`
  - descendant directories named `backup` / `backups` (case-insensitive) → **sensitiveName**

Do **not** treat `db sqlite plist json txt log png jpg gif webp heic mp4` inside cache/temp/log
roots as suspicious — caches are full of them (false positives would bury real warnings).

### 4.2 Assessment (pure, deterministic: `now` and running apps come from `ScanContext`)

| Rule | Applies | Severity / kind | Message (examples) |
|------|---------|-----------------|--------------------|
| content: userContent | `inspectsContents` | danger / userContent | `Contains your files (3 documents, e.g. archives/x.patch)` |
| content: credentials | `inspectsContents` | danger / credentials | `Contains keys or credentials (e.g. id_rsa)` |
| content: VM / sparse disk | `inspectsContents` | danger / diskImage | `Contains a virtual-machine or disk image (e.g. vm.utm)` |
| content: special files > 0 | `inspectsContents` | danger / liveConnection | `A running process is connected through it (2 sockets/pipes)` |
| content: unsavedWork | `inspectsContents` | danger / unsavedWork | `Holds an in-progress document save` |
| top-level name matches `backup|keychain|wallet|credential|secret|password|passwd|private[-_ ]?key|ssh|gnupg|vault|mnemonic|seed phrase|recovery[-_ ]?key|licen[cs]e` (case-insensitive), or a descendant `backup(s)` dir | `inspectsContents` | danger / sensitiveName | `Name suggests important data ("Backups")` |
| `CautionRules` installed payloads (extend list: `pypoetry`, `pre-commit`, `huggingface`, `torch`, `whisper`, `bazel`, `Bazel`, `selenium`, `JetBrains`, `com.apple.mediaanalysisd`, `com.apple.photoanalysisd`) and DeviceSupport | always | caution / costlyToRegenerate | existing notes |
| owner prefixes: any running app's bundle ID has a prefix in `ownerBundleIDPrefixes` | policy | caution / appRunning | `Xcode is running — quit it first` |
| `matchItemsToRunningApps`: item name equals a running bundle ID; or item name starts with `bundleID + "."`; or bundle ID starts with `itemName + "."` when the item name has ≥ 3 dot-separated parts; or item name equals the app name (all case-insensitive). Also `instruments*.ktrace` ↔ `com.apple.dt.Instruments` | policy | caution / appRunning | `Brave Browser is running — quit it first` |
| `lastUsed` within `activityWindow` of `now` | policy | caution / inUse | `Used 12 minutes ago — may be in use` |
| `addedToDirectoryDate` within `recentlyAddedWindow` (nil date → no warning) | policy | caution / recentlyTrashed | `Moved to the Trash 2 days ago` |
| `isMacOSManaged` and name starts with `com.apple.` or is `mds` | policy | caution / systemManaged | `Managed by macOS — may need a restart to rebuild` |
| curated sensitive Apple daemon caches anywhere: `com.apple.bird`, `CloudKit`, `com.apple.cloudd`, `com.apple.nsurlsessiond`, `com.apple.appstore`, `com.apple.appstoreagent`, `com.apple.SoftwareUpdate`, `com.apple.akd`, `com.apple.containermanagerd`, `com.apple.HomeKit`, `com.apple.homed`, `FamilyCircle`, `com.apple.passd`, names starting `com.apple.findmy` / `com.apple.icloud` | always | caution / systemManaged | `Used by macOS background services (iCloud, downloads…)` |
| `isSharedSystemWide` | policy | caution / sharedSystemWide | `System-wide cache shared by all users` |

Rules accumulate (an item can carry several warnings; order them danger first).
Relative times: "just now", "12 minutes ago", "3 hours ago", "2 days ago".

**Danger ⇒ recoverable.** A scanner item with any danger warning gets
`removalMode = .trash` (never `.delete`).

### 4.3 Standard root policies

| Root | Policy |
|------|--------|
| `~/Library/Caches` | `matchItemsToRunningApps`, `activityWindow` 1 h |
| `~/Library/Logs` | `.none` (deleting logs is harmless) |
| `$TMPDIR` (`…/T`) | `matchItemsToRunningApps`, `activityWindow` **3 days** (macOS's own temp idle window) |
| `…/C` (`DARWIN_USER_CACHE_DIR`) | `matchItemsToRunningApps`, `activityWindow` 1 h, `isMacOSManaged` |
| `/Library/Caches` | `isSharedSystemWide` |
| `~/.Trash`, `/Volumes/*/.Trashes/<uid>` | `recentlyAddedWindow` **7 days**, `inspectsContents: false` |
| Xcode DerivedData | owners `com.apple.dt.Xcode`, `activityWindow` 1 h |
| Xcode * DeviceSupport | owners `com.apple.dt.Xcode` |
| CoreSimulator/Caches | owners `com.apple.dt.Xcode`, `com.apple.iphonesimulator` |
| npm / Yarn / pip / Homebrew / CocoaPods caches | `activityWindow` 1 h |
| `.gradle/caches` | owners `com.google.android.studio`, `com.jetbrains.`, `activityWindow` 1 h |

### 4.4 Large & Old Files (per file)

Already opt-in and Trash-only. Add warnings:
- **danger / appData**: inside `~/Library` (except `~/Library/Mobile Documents` and
  `~/Library/CloudStorage`), `/Library`, `/System`, `/Applications`, `/usr`, `/opt`,
  `/private`, `/var`, `/etc`, `/bin`, `/sbin` → `Inside an app's or the system's data — moving it can break an app`
- **caution / cloudSynced**: under `~/Library/Mobile Documents`, `~/Library/CloudStorage`, or
  `isUbiquitousItem == true` → `Synced to the cloud — removing it removes it from your other devices too`
- **caution / projectDependency**: a path component is `node_modules`, `Pods`, `Carthage`,
  `venv`, `.venv`, `vendor`, `bower_components`, `DerivedData`
- **danger / diskImage**: VM / sparse extensions (as 4.1)
- **danger / database**: `sqlite sqlite3 sqlitedb db realm mdb accdb fmp12`
- **danger / credentials**: as 4.1
- **caution / inUse**: modified within 7 days → `Modified 2 days ago — may still be in use`
- Hard block (never offered, never trashed): `LargeOldFilesModule.protectedPaths` —
  `~/Library/Keychains`, `/Library/Keychains`, `/System`, `/usr`, `/bin`, `/sbin`,
  `/private/etc`, `/private/var/db` — used as the denylist for both its scan guard and
  `cleaningGuard()`.

### 4.5 Parallel scanning

`DirectoryJunkScanner` flattens all `(root, child)` pairs and profiles them concurrently
(`DispatchQueue.concurrentPerform` + an `OSAllocatedUnfairLock`-guarded result buffer —
no unsynchronized shared mutation). Output must be **deterministic**: root order, then
child path. Progress is reported per finished child (throttled to ≤ ~100 callbacks).
The SafetyGuard validation and `isDeletableFile` gate are unchanged.

## 5. App (SwiftUI)

### 5.1 AppModel
- `volumes: [VolumeInfo]`, `startupVolume`, `refreshVolumes()` (runs `mountedVolumes()`
  off the main actor). Refresh on launch, after every scan, after every clean (immediately
  and again ~2 s later — APFS frees space asynchronously), on `NSWorkspace`
  did-mount / did-unmount / did-rename notifications, and every 60 s.
- `scanContext()`: snapshot `NSWorkspace.shared.runningApplications` (activation policy
  `.regular` or `.accessory`) into `[RunningApp]` on the main actor; pass it to every
  `module.scan(context:progress:)` (full scan, single-module rescan, self-test).
- Overall progress = mean of per-module progress, hopped to the main actor, monotonic.
- **One selection path.** `requestSelection(_ items:)` uses `SelectionGate`: safe items are
  selected at once; flagged ones become `pendingSelection` (an `Identifiable` request) for
  the alert. `confirmSelection(_:)`, `cancelSelection()`, `deselect(_:)`. Every checkbox
  (item rows, category rows, Large & Old rows) goes through these. Bindings' getters read
  `isSelected`, so cancelling leaves the box unchecked with no extra state.
- `estimatedReclaimableBytes(on:)`: selected items on that volume with `removalMode == .delete`
  (Trash-mode items free nothing until the Trash is emptied).

### 5.2 Views
- **CapacityRing** (startup disk on the idle screen): track + used arc coloured by level
  (normal = `Theme.accent`, low = `Theme.accentWarm`, critical = `Theme.danger`), centre shows
  available bytes, "available of <total>", and the drive name. Accessible label.
- **CapacityBar** (compact): capsule bar, same colours; optional highlighted
  "reclaimable" tail segment.
- **Sidebar "Storage" section**: one non-selectable row per volume — drive icon
  (`internaldrive` / `externaldrive`; `lock` badge if read-only), name, `CapacityBar`,
  "X free of Y"; tooltip mentions purgeable space.
- **Results header**: startup-disk `CapacityBar` with the reclaimable tail and
  "Macintosh HD · 402 GB available → ≈ 415 GB after cleaning (estimate)".
- **Flagged rows**: severity icon (danger `exclamationmark.triangle.fill` in `Theme.danger`,
  caution `exclamationmark.circle.fill` in `Theme.accentWarm`) + first message; all messages
  in the tooltip; danger rows add "moves to Trash". Context menu on every row:
  **Reveal in Finder**, **Copy Path**.
- **Category checkbox is tri-state** (all / some / none). Clicking all-or-some deselects the
  group; clicking none calls `requestSelection(group)` (safe ones select, flagged ones ask).
- **Module header** shows "N need review" when it has flagged items.
- **Selection alert** (attached once, at `DetailView`): one item → title
  `"<name>" may not be safe to delete`, message = its warnings (+ "It will be moved to the
  Trash so you can restore it." for danger), buttons **Select Anyway** (destructive) /
  **Cancel**. Several → `N items need review`, up to 4 "• name — first warning" lines and
  "…and K more", buttons **Select N Flagged Items** (destructive) / **Cancel**.
- **Clean confirmation**: when the selection contains flagged items, add
  "Includes N flagged items you chose. Items with serious warnings go to the Trash instead
  of being deleted."
- **Completion banner**: "Freed X" uses `deletedBytes`; if `trashedCount > 0` add
  "· N moved to Trash (Y) — recoverable". Refresh volumes afterwards.
- **Self-test** (`OWL_SELFTEST=list`): also print volumes, and for every listed item its tag
  (`[auto]`, `[opt-in]`, `[caution]`, `[DANGER]`) and its warning messages.

Target stays **macOS 14**: no newer-only APIs.

## 6. Tests (Kit)

Existing tests keep their assertions. New tests (TempSandbox-based, `ScanContext` with an
injected `now` — never sleep):
- profile walk: size equals `DiskSizer`; `lastUsed` is the newest descendant; a named pipe
  (`mkfifo`) is counted as a special file; documents / patch / git-bundle file vs `.bundle`
  directory; VM disk vs plain `.dmg` (not flagged); credentials by extension and by name.
- each 4.2 rule fires (and does **not** fire when its condition is absent); running-app
  matching both directions + app name; owner prefixes; `inspectsContents: false` suppresses
  content rules; danger ⇒ `.trash` removal; flagged ⇒ not default-selected.
- standard roots carry the 4.3 policies.
- Large & Old: each 4.4 rule; `protectedPaths` blocks scan and clean.
- parallel scan returns the same items, in the same order, as a sequential reference.

## 7. Revisions after independent review (2026-12-17)

An independent review of the implementation found no path that selects or deletes an
already-flagged item without the alert. It found gaps where risky items could still go
**unflagged**. These revisions take precedence over the sections above:

1. **Re-check right before cleaning (`CleanPreflight`).** Verdicts go stale: an app may
   start, or a patch may be written into a cache folder, after the user reviews the list.
   `clean()` takes a fresh `ScanContext` and re-assesses every selected item via
   `CleanupModule.reassess(_:context:)`. Any item that is now riskier than when it was
   reviewed (unflagged → flagged, caution → danger) is **held back**, not removed. It is
   reported in `CleanOutcome.heldBack` and unselected, so a rescan shows it with its new
   warnings. Items with unchanged or lower risk proceed exactly as reviewed.
2. **Package-manager trees are a caution, not silence.** In `checkouts`,
   `SourcePackages`, `node_modules`, `Pods`, `Carthage`, `site-packages`,
   `bower_components` and `vendor`, documents, keys and backup folders become a
   `dependencyContent` finding. That produces caution / `projectDependency`
   ("Package checkouts include documents or keys (e.g. …) — usually third-party, check
   first"). It is neither danger "your files" (SwiftPM checkouts ship `.patch` / `.docx`)
   nor dropped (it could be the user's own repository).
3. **Vendor-named cache folders match running apps.** A folder name without dots, minus
   any `Software` suffix, that equals a running app's bundle-ID vendor matches that app:
   `Google` ↔ `com.google.Chrome`, `BraveSoftware` ↔ `com.brave.Browser`,
   `Mozilla` ↔ `org.mozilla.firefox`. Apple is excluded.
4. **Unknown trash date is flagged.** On drives that don't record date-added (exFAT, FAT),
   Trash items get caution "This drive doesn't record when items were trashed".
5. **No double offers.** `~/Library/Caches` excludes the children that are Developer roots
   (`Yarn`, `pip`, `Homebrew`, `CocoaPods`) via `RootPolicy.excludedChildNames`.
6. **`TemporaryItems` counts only when non-empty.** macOS leaves empty ones in many daemon
   temp folders; only something inside one is an in-progress save.
7. **Selection is per path.** If a path is flagged in any module, ticking an unflagged
   twin goes through the warning, and the path is never pre-selected.
8. **Alerts:** Cancel is the default (Return) button. Bulk alerts list danger items first.
9. **Rescans:** a superseded single-module rescan's results are dropped (per-module
   generation guard).
10. **Startup disk:** numbers come from the home folder's volume only when it is the
    startup Data volume; otherwise from `/`.

Effect on the author's Mac:
- DANGER drops from 8 to 3 genuine items: `build-cli`, and two caches holding Chromium
  saved-login stores.
- The running Brave cache is now flagged.
- A dry-run clean held back one item that changed in the seconds after its scan.
