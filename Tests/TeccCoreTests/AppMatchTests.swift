import Testing
@testable import TeccCore

struct AppMatchTests {
    private func app(_ path: String, _ bundleID: String, _ names: String..., resolved: String? = nil) -> AppCandidate {
        AppCandidate(path: path, resolvedPath: resolved ?? path, bundleID: bundleID, names: names)
    }

    private func find(_ name: String, _ apps: [AppCandidate]) -> String? {
        AppMatch.find(name, among: apps, excluded: ExcludedApps(), home: "/Users/someone")?.path
    }

    private var notes: AppCandidate { app("/System/Applications/Notes.app", "com.apple.Notes", "Notes", "Notizen") }
    private var notesPlus: AppCandidate { app("/Applications/Notes Plus.app", "org.example.plus", "Notes Plus") }

    @Test func namesMatchExactlyExceptForCaseAndEnding() {
        for name in ["Notes", "notes", "NOTES.APP", " Notes ", "notizen"] {
            #expect(find(name, [notes, notesPlus]) == notes.path)
        }
        for name in ["Note", "Notes P", "Not es", "", " ", ".app"] {
            #expect(find(name, [notes, notesPlus]) == nil)
        }
    }

    @Test func pathsAndAddressesAreNeverNames() {
        let odd = app("/Applications/Odd.app", "org.example.odd", "/Applications/Odd.app", "https://example.org", "a:b", "Odd")
        for name in ["/Applications/Odd.app", "https://example.org", "a:b", "../Odd"] { #expect(find(name, [odd]) == nil) }
        #expect(find("Odd", [odd]) == odd.path)
    }

    @Test func severalMatchesAreRefused() {
        let other = app("/Applications/Notes.app", "org.example.notes", "Notes")
        #expect(find("Notes", [notes, other]) == nil)
        // Also when only one of them could be opened.
        #expect(find("Notes", [notes, app("/tmp/Notes.app", "org.example.notes", "Notes")]) == nil)
    }

    @Test func theSameAppFoundTwiceIsOneMatch() {
        #expect(find("Notes", [notes, app("/System/Applications/Notes.app", "com.apple.Notes", "Notes")]) == notes.path)
        // What macOS gives for the hidden link in /Applications.
        let real = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
        let link = app("/Applications/Safari.app", "com.apple.Safari", "Safari", resolved: real)
        let running = app(real, "com.apple.Safari", "Safari")
        #expect(find("Safari", [link, running]) == link.path)
        #expect(find("Safari", [running, link]) == link.path)
    }

    @Test func excludedAppsAreRefused() {
        #expect(find("Passwords", [app("/System/Applications/Passwords.app", "com.apple.Passwords", "Passwords")]) == nil)
        #expect(find("Helper", [app("/Applications/Helper.app", "com.1password.1password.helper", "Helper")]) == nil)
        #expect(find("Nameless", [app("/Applications/Nameless.app", "", "Nameless")]) == nil)
    }

    @Test func onlyAppsInTheThreeFoldersAreOpened() {
        func isOpened(_ path: String, resolved: String? = nil) -> Bool {
            find("It", [app(path, "org.example.it", "It", resolved: resolved)]) != nil
        }
        for path in ["/Applications/It.app", "/Applications/Utilities/It.app", "/System/Applications/It.app",
                     "/Users/someone/Applications/It.app"] { #expect(isOpened(path), "\(path)") }
        for path in ["/tmp/It.app", "/ApplicationsX/It.app", "/Users/other/Applications/It.app", "/Applications/It",
                     "/Applications/../tmp/It.app", "/Applications/Other.app/Contents/It.app",
                     "/System/Library/CoreServices/It.app"] { #expect(!isOpened(path), "\(path)") }
        // A link must not lead out of them, except to a part of macOS itself.
        #expect(!isOpened("/Applications/It.app", resolved: "/tmp/It.app"))
        let cryptex = "/System/Volumes/Preboot/Cryptexes/"
        #expect(isOpened("/Applications/It.app", resolved: cryptex + "App/System/Applications/It.app"))
        for resolved in [cryptex + "It.app", cryptex + "OS/It.app", cryptex + "App/System/Library/It.app",
                         cryptex + "App/System/Applications/../It.app", cryptex + "App/System/Applications/Sub/It.app",
                         cryptex + "App/System/Applications/A.app/It.app", "/System/Cryptexes/App/It.app"] {
            #expect(!isOpened("/Applications/It.app", resolved: resolved), "\(resolved)")
        }
    }

    @Test func finderIsTheOnlyAppOutsideThem() {
        let path = "/System/Library/CoreServices/Finder.app"
        #expect(find("Finder", [app(path, "com.apple.finder", "Finder")]) == path)
        #expect(find("Finder", [app(path, "org.example.finder", "Finder")]) == nil)
        #expect(find("Finder", [app(path, "com.apple.finder", "Finder", resolved: "/tmp/Finder.app")]) == nil)
        #expect(find("Finder", [app("/tmp/Finder.app", "com.apple.finder", "Finder")]) == nil)
        #expect(find("Dock", [app("/System/Library/CoreServices/Dock.app", "com.apple.dock", "Dock")]) == nil)
        #expect(find("Dock", [app("/System/Library/CoreServices/Dock.app", "com.apple.finder", "Dock")]) == nil)
    }

    @Test func helpersOfExcludedAppsAreExcludedToo() {
        let excluded = ExcludedApps()
        for id in ["local.tecc.app", "LOCAL.TECC.APP", "com.apple.Passwords", "com.apple.Passwords.MenuBarExtra",
                   "com.1password.1password.helper", ""] { #expect(excluded.contains(id), "\(id)") }
        for id in ["com.apple.Notes", "com.apple.PasswordsX", "local.tecc", "com.apple"] {
            #expect(!excluded.contains(id), "\(id)")
        }
    }
}
