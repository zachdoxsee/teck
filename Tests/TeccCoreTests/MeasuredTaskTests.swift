import Foundation
import Testing
@testable import TeccCore

private let measure = URL(filePath: #filePath).appending(path: "../../../measure").standardizedFileURL

struct MeasuredTaskTests {
    private let tasks: [MeasuredTask]
    init() throws { tasks = try MeasuredTask.load(from: measure) }

    @Test func theTenTasksAreThere() {
        #expect(tasks.map(\.id) == [
            "open-app", "find-file", "rename-file", "make-note", "edit-note", "add-event", "search-web", "fill-form",
            "change-setting", "send-message",
        ])
        #expect(tasks.filter { $0.check == .files }.map(\.id) == ["find-file", "rename-file"])
        #expect(tasks.filter { $0.check == .setting }.map(\.id) == ["change-setting"])
        #expect(tasks.filter(\.needsAddress).map(\.id) == ["send-message"])
        #expect(tasks.first { $0.id == "fill-form" }?.files == .form)
    }

    @Test func nothingIsLeftToFillIn() throws {
        for task in tasks {
            let request = try #require(task.request(folder: "Find 1", address: "someone@example.com"))
            #expect(!request.contains("{") && !task.setup(folder: "Find 1").contains("{"), "\(task.id)")
        }
    }

    @Test func aRequestNeedsItsAddress() throws {
        let task = try #require(tasks.first { $0.needsAddress })
        #expect(task.request(folder: nil, address: nil) == nil)
        for bad in ["", "x", "@x.org", "x@", "a@b@c", "a b@c.org", "a@c.org\nb@c.org", "a@c.org,b@c.org", "“a@c.org”"] {
            #expect(task.request(folder: nil, address: bad) == nil, "\(bad)")
        }
        #expect(task.request(folder: nil, address: " a.b+c@d-e.org \n")?.contains(" a.b+c@d-e.org ") == true)
    }

    /// Nobody's address belongs in the project.
    @Test func noAddressIsInTheTasks() throws {
        for name in ["tasks.json", "form.html", "README.md"] {
            #expect(try !String(contentsOf: measure.appending(path: name), encoding: .utf8).contains("@"), "\(name)")
        }
    }

    @Test func theFormStaysOnThisMac() throws {
        let form = try String(contentsOf: measure.appending(path: "form.html"), encoding: .utf8).lowercased()
        for part in ["http:", "https:", "//", "src=", "href", "url(", "import", "fetch", "action="] {
            #expect(!form.contains(part), "\(part)")
        }
        #expect(form.contains("default-src 'none'"))
        #expect(form.contains("preventdefault"))
    }

    @Test func aBrokenListIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = folder.appending(path: "tasks.json")
        func task(_ id: String, _ more: String = #""check":"question","question":"q""#) -> String {
            #"{"id":"\#(id)","title":"t","setup":"s","request":"r",\#(more)}"#
        }
        func load(_ tasks: [String]) throws -> [MeasuredTask] {
            try Data("[\(tasks.joined(separator: ","))]".utf8).write(to: list)
            return try MeasuredTask.load(from: folder)
        }
        let nine = (1...9).map { task("task-\($0)") }
        #expect(throws: MeasureProblem.self) { try MeasuredTask.load(from: folder) }
        #expect(try load(nine + [task("last")]).count == 10)
        #expect(throws: MeasureProblem.self) { try load(nine) }
        for bad in [task("task-1"), task("Some words"), task("x", #""check":"question""#), task("x", #""check":"files""#),
                    task("x", #""check":"files","files":"form""#), task("x", #""check":"other""#)] {
            #expect(throws: MeasureProblem.self, "\(bad)") { try load(nine + [bad]) }
        }
    }

    @Test func theFolderIsGivenOrTheOneOfTheProject() {
        func folder(_ arguments: String...) -> String {
            MeasuredTask.folder(arguments: arguments, currentDirectory: URL(filePath: "/work/repo")).path
        }
        #expect(folder("Tecc", "--measure") == "/work/repo/measure")
        #expect(folder("Tecc", "--measure", "/some/measure") == "/some/measure")
        #expect(folder("Tecc", "--measure", "other") == "/work/repo/other")
    }
}

struct StartCheckTests {
    @Test func whatIsMissingIsNamed() {
        #expect(StartCheck.problem(hasKey: true, missingAccess: []) == nil)
        let key = StartCheck.problem(hasKey: false, missingAccess: [])
        #expect(key?.contains("no Gemini key") == true)
        let both = StartCheck.problem(hasKey: false, missingAccess: ["Accessibility", "Screen Recording"])
        #expect(both?.contains("no Gemini key") == true)
        #expect(both?.contains("Accessibility, Screen Recording") == true)
    }

    @Test func aClickOnANewQuestionDoesNotCountAtOnce() {
        #expect(!AnswerClick.counts(pressed: 10.2, shown: 10))
        #expect(!AnswerClick.counts(pressed: 10.99, shown: 10))
        #expect(!AnswerClick.counts(pressed: 9, shown: 10))
        #expect(AnswerClick.counts(pressed: 11, shown: 10))
    }
}

struct SettingWatchTests {
    @Test func theChangeAndTheReturnHaveToBeSeen() {
        for (values, isDone) in [
            ([true, true], false), ([true, false], false), ([true, false, true], true), ([false, true, true, false], true),
            ([true, false, true, false], false),
        ] {
            var watch = SettingWatch(values[0])
            for value in values.dropFirst() { watch.see(value) }
            #expect(watch.wasChangedAndReturned == isDone, "\(values)")
            #expect(watch.isBack == (values.first == values.last))
        }
    }
}
