import Foundation
import Testing
@testable import OWLCleanerKit

@Suite("ItemProfiler — one metadata-only walk per item")
struct ItemProfilerTests {

    private let day: TimeInterval = 86_400

    @Test("size equals DiskSizer and the sum of regular files; symlinks are not followed")
    func sizeMatchesDiskSizer() {
        let box = TempSandbox()
        let item = box.makeDir("item")
        let a = box.makeFile("item/a.bin", bytes: 5_000)
        let b = box.makeFile("item/sub/b.bin", bytes: 9_000)
        box.makeFile("outside/huge.bin", bytes: 1_000_000)
        box.makeSymlink("item/link", to: box.url("outside"))

        let profile = ItemProfiler.profile(of: item)
        let sizer = DiskSizer()
        #expect(profile.allocatedBytes == sizer.allocatedSize(of: item))
        #expect(profile.allocatedBytes == sizer.allocatedSize(of: a) + sizer.allocatedSize(of: b))
        #expect(profile.isDirectory)
    }

    @Test("documents and keys inside package-manager trees are reported as dependency content, not dropped")
    func dependencyTreesAreDependencyContent() {
        let box = TempSandbox()
        // Real case: DerivedData/<proj>/SourcePackages/checkouts/<pkg>/… ships .patch / .docx files.
        box.makeFile("dd/SourcePackages/checkouts/firebase/cmake/fix.patch", bytes: 100)
        box.makeFile("dd/SourcePackages/checkouts/realm/doc/design.docx", bytes: 100)
        box.makeFile("cache/node_modules/ssh2/test/fixtures/id_rsa", bytes: 100)
        box.makeFile("cache/Pods/Lib/Docs/guide.pdf", bytes: 100)
        box.makeFile("cache/backup-tool/node_modules/x/backups/readme.txt", bytes: 100)

        let dd = ItemProfiler.profile(of: box.url("dd"))
        #expect(Set(dd.findings.keys) == [.dependencyContent])
        #expect(dd.findings[.dependencyContent]?.count == 2)
        let cache = ItemProfiler.profile(of: box.url("cache"))
        #expect(Set(cache.findings.keys) == [.dependencyContent])
        #expect(cache.findings[.dependencyContent]?.count == 3)   // id_rsa, guide.pdf, backups/

        // The user's own work next to a checkout is still found, and so is a live
        // socket/pipe or an in-progress save inside one.
        box.makeFile("dd/archives/uncommitted.patch", bytes: 100)
        box.makeDir("dd/SourcePackages/checkouts/realm/TemporaryItems")
        box.makeFile("dd/SourcePackages/checkouts/realm/TemporaryItems/save.tmp", bytes: 100)
        let profile = ItemProfiler.profile(of: box.url("dd"))
        #expect(profile.findings[.userContent]?.example == "archives/uncommitted.patch")
        #expect(profile.findings[.userContent]?.count == 1)
        #expect(profile.findings[.unsavedWork] != nil)

        // Leaving the tree ends it: a sibling folder after it is classified normally.
        box.makeFile("z/node_modules/pkg/notes.pdf", bytes: 100)
        box.makeFile("z/zz-mine/thesis.pdf", bytes: 100)
        let z = ItemProfiler.profile(of: box.url("z"))
        #expect(z.findings[.userContent]?.example == "zz-mine/thesis.pdf")
        #expect(z.findings[.dependencyContent]?.example == "node_modules/pkg/notes.pdf")
    }

    @Test("a top-level file is sized as itself")
    func topLevelFile() {
        let box = TempSandbox()
        let file = box.makeFile("one.bin", bytes: 7_000)
        let profile = ItemProfiler.profile(of: file)
        #expect(profile.allocatedBytes >= 7_000)
        #expect(!profile.isDirectory)
    }

    @Test("lastUsed is the newest descendant: file and directory mtimes, file atimes, never directory atimes")
    func lastUsedIsNewestDescendant() {
        let box = TempSandbox()
        box.makeFile("item/old.bin", bytes: 100)
        box.makeFile("item/x/deep/new.bin", bytes: 100)
        let base = wholeSeconds(Date().addingTimeInterval(-60 * day))
        box.setDatesRecursively("item", accessed: base, modified: base)
        let item = box.url("item")
        #expect(ItemProfiler.profile(of: item).lastUsed == base)

        // A deep file's modification wins.
        box.setDates("item/x/deep/new.bin", accessed: base, modified: base + 5 * day)
        #expect(ItemProfiler.profile(of: item).lastUsed == base + 5 * day)

        // A regular file's access date counts.
        box.setDates("item/old.bin", accessed: base + 10 * day, modified: base)
        #expect(ItemProfiler.profile(of: item).lastUsed == base + 10 * day)

        // A directory's access date is ignored (listing a folder touches it)…
        box.setDates("item/x", accessed: base + 20 * day, modified: base)
        #expect(ItemProfiler.profile(of: item).lastUsed == base + 10 * day)

        // …but its modification date counts.
        box.setDates("item/x", accessed: base, modified: base + 15 * day)
        #expect(ItemProfiler.profile(of: item).lastUsed == base + 15 * day)
    }

    @Test("a named pipe is counted as a special file")
    func namedPipeIsSpecial() {
        let box = TempSandbox()
        box.makeFile("item/data.bin", bytes: 1_000)
        box.makeFIFO("item/live.pipe")
        let profile = ItemProfiler.profile(of: box.url("item"))
        #expect(profile.specialFileCount == 1)

        box.makeFile("plain/data.bin", bytes: 1_000)
        #expect(ItemProfiler.profile(of: box.url("plain")).specialFileCount == 0)
    }

    @Test("documents, patches and git-bundle files are user content; a .bundle directory is code")
    func userContent() {
        let box = TempSandbox()
        box.makeFile("work/archives/app-uncommitted.patch", bytes: 100)
        box.makeFile("work/archives/repo.bundle", bytes: 100)          // git bundle (a file)
        box.makeFile("work/build/notes.docx", bytes: 100)
        box.makeFile("work/build/output.o", bytes: 100)
        let work = ItemProfiler.profile(of: box.url("work"))
        #expect(work.findings[.userContent]?.count == 3)
        // Shallowest first, then alphabetical: deterministic and easy to find.
        #expect(work.findings[.userContent]?.example == "archives/app-uncommitted.patch")

        box.makeFile("code/Foo.bundle/Contents/Info.plist", bytes: 100)  // code bundle (a directory)
        box.makeFile("code/Foo.bundle/Contents/Resources/icon.png", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("code")).findings[.userContent] == nil)
    }

    @Test("single-file formats match files only: a folder named like a domain is not a document")
    func fileFormatsMatchFilesOnly() {
        let box = TempSandbox()
        box.makeFile("safari/RemoteNotifications/web.claude.ai/state.plist", bytes: 100)   // a directory
        box.makeFile("safari/Hosts/docs.example.pdf/index.json", bytes: 100)               // a directory
        #expect(ItemProfiler.profile(of: box.url("safari")).findings[.userContent] == nil)

        box.makeFile("art/logo.ai", bytes: 100)                                           // an Illustrator file
        #expect(ItemProfiler.profile(of: box.url("art")).findings[.userContent]?.example == "logo.ai")

        // Formats that may be packages match as directories too.
        box.makeFile("decks/Pitch.key/Index.zip", bytes: 100)
        box.makeFile("notes/Draft.rtfd/TXT.rtf", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("decks")).findings[.userContent] == .init(count: 1, example: "Pitch.key"))
        #expect(ItemProfiler.profile(of: box.url("notes")).findings[.userContent] == .init(count: 1, example: "Draft.rtfd"))
    }

    @Test("nothing inside an app or code bundle is user content (e.g. a bundle's own `x.bundle` executable)")
    func codeBundleInsidesAreNotUserContent() {
        let box = TempSandbox()
        box.makeFile("symbols/Bundles/tones.bundle.bundle/tones.bundle", bytes: 100)   // executable named *.bundle
        box.makeFile("symbols/Viewer.app/Contents/Resources/Help.pdf", bytes: 100)
        box.makeFile("symbols/Kit.framework/Resources/Guide.pdf", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("symbols")).findings[.userContent] == nil)

        // A git bundle next to (not inside) a code bundle is still found.
        box.makeFile("mixed/Foo.bundle/Contents/Info.plist", bytes: 100)
        box.makeFile("mixed/repo.bundle", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("mixed")).findings[.userContent] == .init(count: 1, example: "repo.bundle"))

        // A top-level git bundle file is found too.
        let gitBundle = box.makeFile("backup-main.bundle", bytes: 100)
        #expect(ItemProfiler.profile(of: gitBundle).findings[.userContent]?.count == 1)
    }

    @Test("the item itself is classified, and package directories count once")
    func itemItselfAndPackages() {
        let box = TempSandbox()
        let patch = box.makeFile("fix.patch", bytes: 100)
        #expect(ItemProfiler.profile(of: patch).findings[.userContent] == .init(count: 1, example: "fix.patch"))

        // An .xcarchive is one piece of user content; its insides are not counted again.
        box.makeFile("exports/My.xcarchive/Products/Docs/manual.pdf", bytes: 100)
        box.makeFile("exports/My.xcarchive/Info.plist", bytes: 100)
        let exports = ItemProfiler.profile(of: box.url("exports"))
        #expect(exports.findings[.userContent] == .init(count: 1, example: "My.xcarchive"))
    }

    @Test("VM disks and sparse images are disk images; a plain .dmg / .iso is not")
    func diskImages() {
        let box = TempSandbox()
        box.makeFile("vm/disk.qcow2", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("vm")).findings[.diskImage]?.example == "disk.qcow2")

        box.makeFile("utm/Linux.utm/Data/disk.qcow2", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("utm")).findings[.diskImage] == .init(count: 1, example: "Linux.utm"))

        box.makeFile("downloads/installer.dmg", bytes: 100)
        box.makeFile("downloads/distro.iso", bytes: 100)
        box.makeFile("downloads/firmware.img", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("downloads")).findings.isEmpty)
    }

    @Test("credentials are found by extension and by name, including in hidden folders")
    func credentials() {
        let box = TempSandbox()
        box.makeFile("certs/dev.p12", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("certs")).findings[.credentials]?.example == "dev.p12")

        box.makeFile("home/.ssh/id_rsa", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("home")).findings[.credentials]?.example == ".ssh/id_rsa")

        box.makeFile("mcp/mcp-chrome-1/Default/Login Data", bytes: 100)   // Chromium saved passwords
        #expect(ItemProfiler.profile(of: box.url("mcp")).findings[.credentials]?.example == "mcp-chrome-1/Default/Login Data")
        box.makeFile("fox/profile/logins.json", bytes: 100)
        box.makeFile("fox/profile/key4.db", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("fox")).findings[.credentials]?.count == 2)

        box.makeFile("pub/id_rsa.pub", bytes: 100)       // a public key is not a secret
        #expect(ItemProfiler.profile(of: box.url("pub")).findings[.credentials] == nil)
    }

    @Test("unsaved work: a TemporaryItems folder or an in-progress document save")
    func unsavedWork() {
        let box = TempSandbox()
        box.makeFile("TemporaryItems/NSIRD_screencaptureui/rec.tmp", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("TemporaryItems")).findings[.unsavedWork] != nil)

        // An empty TemporaryItems folder (macOS leaves them in many daemons' temp
        // folders) holds no save in progress.
        box.makeDir("daemon/TemporaryItems")
        box.makeFile("daemon/state.bin", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("daemon")).findings[.unsavedWork] == nil)
        box.makeFile("daemon/TemporaryItems/(A Document Being Saved By X)/doc.tmp", bytes: 100)
        let saving = ItemProfiler.profile(of: box.url("daemon")).findings[.unsavedWork]
        #expect(saving?.example == "TemporaryItems")

        box.makeFile("tmp/Report (A Document Being Saved By Pages)/Report.pages", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("tmp")).findings[.unsavedWork] != nil)
    }

    @Test("descendant backup folders are found; the item's own name is left to the name rule")
    func backupFolders() {
        let box = TempSandbox()
        box.makeFile("app/Backups/state.bin", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("app")).findings[.backupFolder]?.example == "Backups")

        box.makeFile("backup/state.bin", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("backup")).findings[.backupFolder] == nil)

        box.makeFile("other/backup.bin", bytes: 100)        // a file, not a folder
        #expect(ItemProfiler.profile(of: box.url("other")).findings[.backupFolder] == nil)
    }

    @Test("files caches are full of are not suspicious")
    func cacheFilesAreNotSuspicious() {
        let box = TempSandbox()
        for ext in ["db", "sqlite", "plist", "json", "txt", "log", "png", "jpg", "gif", "webp", "heic", "mp4", "dmg", "zip"] {
            box.makeFile("cache/entry.\(ext)", bytes: 100)
        }
        let profile = ItemProfiler.profile(of: box.url("cache"))
        #expect(profile.findings.isEmpty)
        #expect(profile.specialFileCount == 0)
    }

    @Test("with content inspection off there are no findings, but size and dates are still collected")
    func inspectionOff() {
        let box = TempSandbox()
        box.makeFile("trashed/report.pdf", bytes: 4_000)
        box.makeFile("trashed/.ssh/id_rsa", bytes: 100)
        let profile = ItemProfiler.profile(of: box.url("trashed"), inspectsContents: false)
        #expect(profile.findings.isEmpty)
        #expect(profile.allocatedBytes > 0)
        #expect(profile.lastUsed != nil)
    }

    @Test("the top-level item's date-added is read (for the Trash window)")
    func dateAdded() {
        let box = TempSandbox()
        box.makeFile("item/a.bin", bytes: 100)
        #expect(ItemProfiler.profile(of: box.url("item")).addedToDirectoryDate != nil)
    }

    @Test("a missing item yields an empty profile")
    func missingItem() {
        let box = TempSandbox()
        let profile = ItemProfiler.profile(of: box.url("nope"))
        #expect(profile.allocatedBytes == 0)
        #expect(profile.findings.isEmpty)
        #expect(profile.lastUsed == nil)
    }
}
