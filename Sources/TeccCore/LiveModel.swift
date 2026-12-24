import Foundation

/// One action the model asks for. `arguments` is always a JSON object.
public struct ToolCall: Sendable, Equatable {
    public let id, name: String
    public let arguments: Data
    /// The connection the call arrived on. A result only goes back on that one.
    let connection: UUID?

    public init(id: String, name: String, arguments: Data) {
        self.init(id: id, name: name, arguments: arguments, connection: nil)
    }

    init(id: String, name: String, arguments: Data, connection: UUID?) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.connection = connection
    }

    /// Compares what was asked, not which connection it came from.
    public static func == (a: ToolCall, b: ToolCall) -> Bool {
        a.id == b.id && a.name == b.name && a.arguments == b.arguments
    }
}

public enum ModelEvent: Sendable, Equatable {
    /// A piece of what the model says.
    case text(String)
    case toolCall(ToolCall)
    /// The model has finished its turn.
    case idle
    /// The connection dropped, along with any tool calls not yet delivered.
    /// Nothing is sent until `connect()` is called again.
    case disconnected
    /// Token use: `{"event_type": ..., "usage": {counts}}`. The counts are for
    /// one turn if the type is `usage_update`, and otherwise for the session so far.
    case usage(Data)
    /// A short reason on one line. The connection may still be open.
    case failed(String)
}

///
/// `nonisolated(nonsending)`, so that a call goes straight from the caller to
/// the model. With a detour, `close()` could overtake an answer sent before it.
public protocol LiveModel: Sendable {
    /// For one consumer only. Ends at `close()`, without the events not yet delivered.
    var events: AsyncStream<ModelEvent> { get }
    nonisolated(nonsending) func connect() async throws
    nonisolated(nonsending) func send(text: String) async throws
    nonisolated(nonsending) func send(frame jpeg: Data) async throws
    nonisolated(nonsending) func send(result: String, isError: Bool, for call: ToolCall) async throws
    /// Ends `events` and stops all sending at once, but may take a second to return.
    nonisolated(nonsending) func close() async
}
