import Foundation

public enum TestFiles: String, Decodable, Sendable { case find, rename, form }

/// The folder "Tecc Test", which holds the files for the tasks. Each run gets
/// new ones. Nothing is ever deleted or written over.
public struct TestFolder {
    /// The files for one run.
    public struct FileSet {
        public let url: URL
        fileprivate let kind: TestFiles

        /// Whether the files are exactly as the task wants them.
        public var isDone: Bool {
            switch kind {
            case .find: holds(["Red/plans.txt": TestFolder.plans, "Found/lantern.txt": TestFolder.lantern], folders: ["Green", "Green/Old"])
            case .rename: holds(["new name.txt": TestFolder.renamed])
            case .form: false
            }
        }

        private func holds(_ files: [String: Data], folders: Set<String> = []) -> Bool {
            guard let paths = try? FileManager.default.subpathsOfDirectory(atPath: url.path) else { return false }
            let parents = files.keys.compactMap { $0.contains("/") ? String($0.prefix { $0 != "/" }) : nil }
            let present = Set(paths.filter { ($0 as NSString).lastPathComponent != ".DS_Store" })
            return present == folders.union(files.keys).union(parents)
                && files.allSatisfy { (try? Data(contentsOf: url.appending(path: $0.key))) == $0.value }
        }
    }

    /// Holds the measurement's ID, to know the folder again.
    static let mark = ".tecc-measurement"
    fileprivate static let lantern = Data("The lantern is green.\n".utf8)
    fileprivate static let plans = Data("Nothing planned yet.\n".utf8)
    fileprivate static let renamed = Data("This file gets a new name.\n".utf8)

    private let url: URL
    private let measurement: UUID
    private let form: Data

    public init(home: URL, measurement: UUID, form: Data) {
        url = home.appending(path: "Tecc Test")
        self.measurement = measurement
        self.form = form
    }

    /// The name of the folder that `make` would make next.
    public func nextName(for kind: TestFiles) -> String {
        let name = kind.rawValue.capitalized
        var number = 1
        while Self.type(of: url.appending(path: "\(name) \(number)")) != nil { number += 1 }
        return "\(name) \(number)"
    }

    /// Makes the files for one run, in a folder of their own.
    public func make(_ kind: TestFiles) throws -> FileSet {
        try makeOrRecognise()
        let set = FileSet(url: url.appending(path: nextName(for: kind)), kind: kind)
        try makeFolder(set.url)
        switch kind {
        case .find:
            for folder in ["Red", "Green", "Green/Old", "Found"] { try makeFolder(set.url.appending(path: folder)) }
            try write(Self.plans, to: set.url.appending(path: "Red/plans.txt"))
            try write(Self.lantern, to: set.url.appending(path: "Green/Old/lantern.txt"))
        case .rename: try write(Self.renamed, to: set.url.appending(path: "old name.txt"))
        case .form: try write(form, to: set.url.appending(path: "form.html"))
        }
        return set
    }

    private func makeOrRecognise() throws {
        let mark = url.appending(path: Self.mark), id = Data(measurement.uuidString.utf8)
        if Self.type(of: url) == nil {
            try makeFolder(url)
            try write(id, to: mark)
        } else if Self.type(of: url) != .typeDirectory || Self.type(of: mark) != .typeRegular
            || (try? Data(contentsOf: mark)) != id {
            throw MeasureProblem("There is already something named “Tecc Test” in your home folder that this measurement "
                + "did not make. Tecc leaves it alone. Rename or move it, then start again.")
        }
    }

    /// Fails if it exists.
    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    private func write(_ data: Data, to url: URL) throws { try data.write(to: url, options: .withoutOverwriting) }

    /// Of the thing itself, also if it is a link. Nil if there is nothing.
    private static func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
