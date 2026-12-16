# 🦉 OWLCleaner

A native macOS app (SwiftUI, Swift 6) that reclaims disk space by scanning
known-safe junk locations, previewing everything with sizes, and cleaning only
on explicit confirmation. A focused, CleanMyMac-style cleaner for your own Mac.

## Modules

| Module | What it cleans | How |
|--------|----------------|-----|
| **System & App Junk** | User & app caches, logs, per-user temp dirs, user-deletable system caches | Hard delete (regenerable) |
| **Trash** | `~/.Trash` and per-volume `.Trashes/$UID` | Hard delete |
| **Developer** | Xcode DerivedData & device support, simulator caches, npm/Yarn/pip/Homebrew/CocoaPods/Gradle caches | Hard delete |
| **Large & Old Files** | Big files in a folder you choose | Moved to **Trash** (recoverable), opt-in only |

## Storage at a glance

Every mounted local drive is shown with a capacity gauge: a ring for the startup disk on
the home screen, a bar per drive in the sidebar, and — while you review results — an
**estimated** "available after cleaning" projection for the startup disk. Gauges turn amber
at 80% used and red at 90%, and refresh after scans, after cleaning, and when drives are
mounted or ejected. "Available" matches Finder: free space plus purgeable space macOS
releases on demand.

## What counts as "deletable"

Being inside `~/Library/Caches` doesn't by itself make a file disposable. OWLCleaner
classifies every candidate into three tiers:

1. **Auto-clean (selected by default)**: genuine, idle, regenerable junk such as caches
   of apps that aren't running, old logs, temp files untouched for 3+ days, Xcode
   DerivedData while Xcode is closed, and package download caches. At worst the owning
   app rebuilds a cache.
2. **Flagged (offered but *deselected*, with a warning)**. Checking a flagged item shows its
   reasons and asks you to confirm first; the final confirmation lists them again.
   - *Caution*: regenerable but costly or possibly in use. This covers:
     - the owning app is running
     - the item was used in the last hour (temp files: within 3 days)
     - it was trashed within the last 7 days
     - it's managed by macOS
     - it's a system-wide cache shared by all users
     - it holds installed payloads (`ms-playwright`, `Cypress`, ML model caches…) or Xcode DeviceSupport symbols
   - *Danger*: it may hold something irreplaceable or break things. This covers:
     - documents, patches, git bundles or Xcode archives
     - keys or credentials
     - virtual-machine or sparse disk images
     - live sockets or pipes
     - in-progress document saves
     - names like "backup" or "wallet"
     If you choose a danger item anyway, it is **moved to the Trash** instead of deleted.
3. **Never offered**: anything outside the curated safe roots, a safe root itself, a
   denylisted path, or a file the app can't delete (surfaced as *"needs elevated access"*).

Large & Old Files are always opt-in and go to the Trash. They're additionally flagged when
a file sits inside app or system data, is cloud-synced, belongs to a project's
dependencies (`node_modules`, `Pods`…), is a database or VM disk, or was modified in the
last week. Keychains and core OS paths are hard-blocked.

Each scan sizes and inspects an item in a single directory walk (metadata only; file
contents are never read) and processes items in parallel. Right-click any row to
**Reveal in Finder** before deciding.

Verdicts are **re-checked right before cleaning**. If an item became riskier after you
reviewed it (say you opened Xcode, or a running app started writing to a cache), it is
held back instead of removed, and a rescan shows why.

## Safety

Deletion is gated by a single, adversarially-tested `SafetyGuard`:

- Every candidate path is **canonicalized via `realpath`** (parent chain resolved,
  leaf kept literal) and must resolve **strictly inside** a configured safe root.
- A safe root itself is never deletable — only its contents.
- A hardcoded **denylist** protects precious locations (`/System`, `~/Documents`,
  `~/Library/Application Support`, …).
- The guard is **re-validated at delete time** (not just at scan), defeating
  time-of-check/time-of-use swaps.
- Deletes only **top-level items** via `FileManager.removeItem` (which removes a
  symlink itself, never its target).
- Items the app cannot delete (root-owned system caches) are surfaced as
  *"needs elevated access"* and never touched.
- A **Dry-run** toggle (Settings) simulates without deleting anything.

## Build & run

```sh
# Run tests
swift test

# Build, bundle into a signed .app, and launch
./Scripts/run.sh

# Just build the bundle (build/OWLCleaner.app)
./Scripts/make_app.sh
```

By default the bundle is **ad-hoc signed**. For development, set a stable signing
identity so the **Full Disk Access** grant survives rebuilds (an ad-hoc signature
changes every build, dropping the grant):

```sh
OWL_SIGN_ID="<Apple Development identity hash or name>" ./Scripts/make_app.sh
# list identities: security find-identity -v -p codesigning
```

### Installing the release build

The `.app` attached to GitHub Releases is **not notarized**, so Gatekeeper will warn
on first launch. Either right-click the app → **Open** → **Open**, or clear the
quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/OWLCleaner.app
```

Building from source (above) avoids this entirely.

### Grant Full Disk Access (one-time)

A real cache cleaner needs to read system/app caches. After first launch:

1. **Settings → Permissions → Open Full Disk Access settings…** (or System
   Settings → Privacy & Security → Full Disk Access).
2. Add and enable **OWLCleaner**.
3. Relaunch.

Without it, OWLCleaner still cleans everything reachable as your user; system
locations are shown as "needs elevated access".

## Architecture

- **`OWLCleanerKit`**: pure, fully unit-tested engine. It holds the models, `SafetyGuard`,
  `Cleaner`, `DiskSizer`, `DirectoryJunkScanner`, the risk rules that flag items,
  `VolumeInspector` (drive capacity), and the four modules.
- **`OWLCleaner`** — SwiftUI app: `AppModel` (`@MainActor @Observable`) runs
  scans concurrently off the main actor via a `TaskGroup` and cleans each
  module's selection through that module's own guard.

Design specs: [`2026-06-17-owlcleaner-design.md`](docs/superpowers/specs/2026-06-17-owlcleaner-design.md),
[`2026-12-17-storage-gauge-and-risk-warnings.md`](docs/superpowers/specs/2026-12-17-storage-gauge-and-risk-warnings.md).

## Out of scope (v1)

Privileged helper for root-owned system caches, app uninstaller, malware scan,
menu-bar widget, scheduling, auto-update, notarization.
