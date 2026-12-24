import Foundation

/// The arguments of a tool call. They come from the model, so each one is nil
/// unless it is there with the right type.
struct ToolArguments: Decodable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private let values: KeyedDecodingContainer<Key>

    init(from decoder: any Decoder) throws { values = try decoder.container(keyedBy: Key.self) }

    /// Nil unless the data is a JSON object.
    init?(_ data: Data) {
        guard let arguments = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = arguments
    }

    /// Strict: 1 is not true, "1" is not 1, and 1.5 is not a whole number.
    private func value<Value: Decodable>(_ name: String) -> Value? {
        try? values.decode(Value.self, forKey: Key(stringValue: name))
    }

    func whole(_ name: String) -> Int? { value(name) }
    func number(_ name: String) -> Double? { value(name) }
    func text(_ name: String) -> String? { value(name) }
    func texts(_ name: String) -> [String]? { value(name) }

    /// Anything but a clear no counts as risky.
    var isRisky: Bool { value("risky") ?? true }

    /// Why the step is needed, on one line. Only for the user to read.
    var why: String? { text("why").flatMap { ApprovalText.cleaned($0, limit: 200) } }
}
