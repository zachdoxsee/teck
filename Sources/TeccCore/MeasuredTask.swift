import Foundation

/// One of the ten tasks in `measure/tasks.json`.
public struct MeasuredTask: Decodable, Sendable {
    public enum Check: String, Decodable, Sendable {
        /// The files of the run prove it.
        case files
        /// The setting was seen to change and to return.
        case setting
        /// Only the user can tell.
        case question
    }

    public let id, title: String
    private let setup, request: String
    public let check: Check
    public let question: String?
    public let files: TestFiles?

    public var needsAddress: Bool { request.contains("{address}") }

    /// `folder` is the name of the folder that was made for this run.
    public func setup(folder: String?) -> String { setup.replacingOccurrences(of: "{folder}", with: folder ?? "") }

    /// Exactly what is sent. Nil without a usable address, if one is needed.
    public func request(folder: String?, address: String?) -> String? {
        var text = request.replacingOccurrences(of: "{folder}", with: folder ?? "")
        if needsAddress {
            guard let address = address.flatMap(Self.usable) else { return nil }
            text = text.replacingOccurrences(of: "{address}", with: address)
        }
        return text
    }

    /// One plain address, so that nothing else can slip into the request.
    private static func usable(_ address: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.wholeMatch(of: /[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+/) == nil ? nil : address
    }

    public static func load(from folder: URL) throws -> [MeasuredTask] {
        let list = folder.appending(path: "tasks.json")
        guard let data = try? Data(contentsOf: list) else {
            throw MeasureProblem("There is no \(list.path). Start Tecc with --measure and the full path of the project's measure folder.")
        }
        guard let tasks = try? JSONDecoder().decode([MeasuredTask].self, from: data), tasks.count == 10,
              Set(tasks.map(\.id)).count == 10, tasks.allSatisfy(\.isComplete) else {
            throw MeasureProblem("\(list.path) does not hold ten complete tasks.")
        }
        return tasks
    }

    private var isComplete: Bool {
        guard id.wholeMatch(of: /[a-z0-9\-]+/) != nil else { return false }
        return switch check {
        case .files: files == .find || files == .rename
        case .setting: true
        case .question: question != nil
        }
    }

    /// What follows `--measure`, or the folder of the project that Tecc was started in.
    public static func folder(arguments: [String], currentDirectory: URL) -> URL {
        let next = (arguments.firstIndex(of: "--measure") ?? arguments.count) + 1
        let path = arguments.indices.contains(next) ? arguments[next] : "measure"
        return path.hasPrefix("/") ? URL(filePath: path) : currentDirectory.appending(path: path)
    }
}

/// What is looked at before a run is put down. A run that cannot start says
/// nothing about the model.
public enum StartCheck {
    /// What the user has to do first. Nil if nothing.
    public static func problem(hasKey: Bool, missingAccess: [String]) -> String? {
        var problems: [String] = []
        if !hasKey { problems.append("There is no Gemini key yet.") }
        if !missingAccess.isEmpty { problems.append("Tecc is missing access: \(missingAccess.joined(separator: ", ")).") }
        guard !problems.isEmpty else { return nil }
        return problems.joined(separator: " ") + " Quit, open Tecc without --measure and see to it there. Nothing was recorded."
    }
}

/// Which clicks on an answer count. Times are system uptimes.
public enum AnswerClick {
    /// So that the second click of a double-click cannot answer the question
    /// that has just appeared.
    static let delay: TimeInterval = 1

    public static func counts(pressed: TimeInterval, shown: TimeInterval) -> Bool { pressed - shown >= delay }
}

/// Follows a setting that is on or off.
public struct SettingWatch: Sendable {
    private let first: Bool
    private var latest: Bool
    private var wasChanged = false

    public init(_ value: Bool) {
        first = value
        latest = value
    }

    public mutating func see(_ value: Bool) {
        latest = value
        if value != first { wasChanged = true }
    }

    public var isBack: Bool { latest == first }
    public var wasChangedAndReturned: Bool { wasChanged && isBack }
}
