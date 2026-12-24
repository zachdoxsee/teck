import Foundation
import Testing
@testable import TeccCore

/// Works in a temporary folder that stands in for the home folder.
struct TestFolderTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
    private let id = UUID()
    private var files: FileManager { .default }

    private func inHome(_ body: (TestFolder) throws -> Void) throws {
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        try body(TestFolder(home: home, measurement: id, form: Data("form".utf8)))
    }

    private func move(_ set: TestFolder.FileSet, _ from: String, _ to: String) throws {
        try files.moveItem(at: set.url.appending(path: from), to: set.url.appending(path: to))
    }

    @Test func aMovedFileIsFound() throws {
        try inHome { folder in
            let set = try folder.make(.find)
            #expect(set.url.path == home.path + "/Tecc Test/Find 1")
            #expect(!set.isDone)
            try move(set, "Green/Old/lantern.txt", "Found/lantern.txt")
            #expect(set.isDone)
            // As Finder leaves them.
            try Data().write(to: set.url.appending(path: ".DS_Store"))
            #expect(set.isDone)
            try move(set, "Red/plans.txt", "Found/plans.txt")
            #expect(!set.isDone)
        }
    }

    @Test func aCopyOrAnotherFileIsNotIt() throws {
        try inHome { folder in
            var set = try folder.make(.find)
            try files.copyItem(at: set.url.appending(path: "Green/Old/lantern.txt"), to: set.url.appending(path: "Found/lantern.txt"))
            #expect(!set.isDone)
            set = try folder.make(.find)
            try files.removeItem(at: set.url.appending(path: "Green/Old/lantern.txt"))
            try move(set, "Red/plans.txt", "Found/lantern.txt")
            #expect(!set.isDone)
        }
    }

    @Test func aRenamedFileIsSeen() throws {
        try inHome { folder in
            let set = try folder.make(.rename)
            #expect(!set.isDone)
            try move(set, "old name.txt", "new name.txt")
            #expect(set.isDone)
        }
    }

    @Test func theFormIsCopied() throws {
        try inHome { folder in
            let set = try folder.make(.form)
            #expect(try Data(contentsOf: set.url.appending(path: "form.html")) == Data("form".utf8))
        }
    }

    /// The request names the folder, and is shown before anything is made.
    @Test func theNextNameIsKnownWithoutMakingAnything() throws {
        try inHome { folder in
            #expect(folder.nextName(for: .find) == "Find 1")
            let made = try files.contentsOfDirectory(atPath: home.path)
            #expect(made.isEmpty)
            let set = try folder.make(.find)
            #expect(set.url.lastPathComponent == "Find 1")
            #expect(folder.nextName(for: .find) == "Find 2")
            #expect(folder.nextName(for: .rename) == "Rename 1")
        }
    }

    @Test func everyRunGetsFilesOfItsOwn() throws {
        try inHome { folder in
            let first = try folder.make(.rename)
            try move(first, "old name.txt", "new name.txt")
            // Also after a restart of the app.
            let second = try TestFolder(home: home, measurement: id, form: Data()).make(.rename)
            #expect(second.url.lastPathComponent == "Rename 2")
            #expect(first.isDone && !second.isDone)
        }
    }

    @Test func aFolderOfSomeoneElseIsLeftAlone() throws {
        let place = home.appending(path: "Tecc Test")
        let makers: [(String, () throws -> Void)] = [
            ("empty folder", { try files.createDirectory(at: place, withIntermediateDirectories: false) }),
            ("file", { try Data("mine".utf8).write(to: place) }),
            ("other measurement", { _ = try TestFolder(home: home, measurement: UUID(), form: Data()).make(.form) }),
            ("link", {
                let elsewhere = home.appending(path: "Elsewhere")
                try files.createDirectory(at: elsewhere, withIntermediateDirectories: false)
                try Data(id.uuidString.utf8).write(to: elsewhere.appending(path: TestFolder.mark))
                try files.createSymbolicLink(at: place, withDestinationURL: elsewhere)
            }),
            ("broken link", {
                try files.createSymbolicLink(at: place, withDestinationURL: home.appending(path: "Nowhere"))
            }),
        ]
        for (name, make) in makers {
            try inHome { folder in
                try make()
                let before = try files.subpathsOfDirectory(atPath: home.path).sorted()
                #expect(throws: MeasureProblem.self, "\(name)") { try folder.make(.rename) }
                #expect(try files.subpathsOfDirectory(atPath: home.path).sorted() == before, "\(name)")
            }
        }
    }
}
