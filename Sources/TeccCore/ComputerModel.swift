import Foundation

/// The screen as the model gets it.
public struct ModelPicture: Sendable, Equatable {
    public let jpeg: Data
    public init(jpeg: Data) { self.jpeg = jpeg }
}

/// Tokens used by one answer.
public struct ModelUsage: Sendable, Equatable {
    /// All of the input, also the part that was `cached`.
    public var input: Int
    /// The part of the input that the service still had, which costs less.
    public var cached: Int
    /// Includes thinking.
    public var output: Int
    /// The part of the input that the service kept for later, which can cost more.
    public var written: Int

    public init(input: Int = 0, cached: Int = 0, output: Int = 0, written: Int = 0) {
        self.input = input
        self.cached = cached
        self.output = output
        self.written = written
    }
}

/// One step the model asks for. `ComputerStep` reads it.
public struct ModelCall: Sendable, Equatable {
    public let id, name: String
    /// Always a JSON object.
    public let arguments: Data
    /// Why the service wants the user to confirm this step first, on one line.
    /// Nil when it does not.
    public let confirm: String?
    /// Why it cannot be done, in words for the model. Nil when it can be tried.
    public let problem: String?

    public init(
        id: String, name: String, arguments: Data = Data("{}".utf8), confirm: String? = nil, problem: String? = nil
    ) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.confirm = confirm
        self.problem = problem
    }
}

/// What became of one call.
public struct CallResult: Sendable, Equatable {
    public let id, name, text: String
    public let isError: Bool
    /// The user confirmed the step that the service had asked about.
    public let acknowledged: Bool

    public init(id: String, name: String, text: String, isError: Bool = false, acknowledged: Bool = false) {
        self.id = id
        self.name = name
        self.text = text
        self.isError = isError
        self.acknowledged = acknowledged
    }
}

/// One answer of the model. Without calls, the model has finished.
public struct ModelTurn: Sendable, Equatable {
    /// What the model says. Can be empty.
    public let text: String
    /// In the order they are to be done.
    public let calls: [ModelCall]
    public let usage: ModelUsage

    public init(text: String, calls: [ModelCall] = [], usage: ModelUsage = ModelUsage()) {
        self.text = text
        self.calls = calls
        self.usage = usage
    }
}

/// A model that sees pictures of the screen and answers with steps to do.
///
/// A cancelled task gets a `CancellationError`, and other failures are a
/// `ComputerModelError`. After one, nothing from that answer is to be done.
public protocol ComputerModel: Sendable {
    /// Starts a new request, which knows nothing of an earlier one.
    func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn
    /// Needs one result for each call of the latest turn. The picture shows
    /// the screen after the last of them.
    func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn
    /// Ends a running request and forgets everything. The model cannot be used again.
    func close() async
}

public enum ComputerModelError: Error, Equatable, LocalizedError {
    /// `close()` was called.
    case closed
    /// Another request is running, or the results do not fit the open calls.
    case outOfTurn
    case keyRefused
    case limitReached
    case modelNotAvailable
    case noConnection
    case timedOut
    case serviceFailed
    case unreadableAnswer
    /// The service did not accept the request. Its reason can be empty, and never holds the key.
    case refused(String)
    /// The model stopped halfway through its answer.
    case notFinished

    public var errorDescription: String? {
        switch self {
        case .closed: "The model connection was closed."
        case .outOfTurn: "The model cannot take this now."
        case .keyRefused: "The AI service did not accept the key. Check the key in Tecc."
        case .limitReached: "The account of your AI key has no credit left or has reached its limit."
        case .modelNotAvailable: "This model is not available for your key."
        case .noConnection: "There is no connection to the AI service. Check your internet connection."
        case .timedOut: "The model did not answer within a minute."
        case .serviceFailed: "The AI service is not working right now. Try again later."
        case .unreadableAnswer: "The model's answer could not be read."
        case .refused(let reason) where reason.isEmpty: "The AI service did not accept the request."
        case .refused(let reason):
            "The AI service did not accept the request: \(reason)" + (reason.hasSuffix(".") ? "" : ".")
        case .notFinished: "The model stopped before its answer was finished."
        }
    }
}

/// Whose model it is. Each has a key of its own.
public enum ModelProvider: String, CaseIterable, Sendable {
    case anthropic, google

    public var company: String {
        switch self {
        case .anthropic: "Anthropic"
        case .google: "Google"
        }
    }

    /// What people call its models.
    public var assistant: String {
        switch self {
        case .anthropic: "Claude"
        case .google: "Gemini"
        }
    }
}

/// The models to choose from, by the services' own names.
public enum ComputerModelChoice: String, CaseIterable, Sendable {
    case opus = "claude-opus-5-6"
    case sonnet = "claude-sonnet-5-6"
    case haiku = "claude-haiku-5-5"
    case carbon = "gemini-4-carbon"
    case helium = "gemini-helium"

    /// A name after `--model` counts before the saved one.
    public static func chosen(arguments: [String], saved: String?) -> Self {
        named(in: arguments).flatMap(Self.init) ?? saved.flatMap(Self.init) ?? .opus
    }

    /// What comes after `--model`, whether or not there is such a model. Nil without it.
    public static func named(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--model") else { return nil }
        return arguments.dropFirst(index + 1).first ?? ""
    }

    public var provider: ModelProvider {
        switch self {
        case .opus, .sonnet, .haiku: .anthropic
        case .carbon, .helium: .google
        }
    }

    public var title: String {
        switch self {
        case .opus: "Claude Opus 5.6"
        case .sonnet: "Claude Sonnet 5.6"
        case .haiku: "Claude Haiku 5.5"
        case .carbon: "Gemini 4 Carbon"
        case .helium: "Gemini Helium"
        }
    }

    /// The model that works the Mac, by whichever service it is.
    public func computer(key: String) -> any ComputerModel {
        switch provider {
        case .anthropic: ClaudeComputer(apiKey: key, model: self)
        case .google: GeminiComputer(apiKey: key, model: self)
        }
    }

    /// Dollars per million tokens in December 2026, for the paid tier from
    /// https://aistudio.google.com/docs/pricing and from
    /// https://platform.claude.com/docs/en/about-claude/pricing. `written` is
    /// for input kept for five minutes. Haiku costs five times as much for a
    /// request of more than 100,000 tokens, which is not counted here.
    public var prices: (input: Double, cached: Double, output: Double, written: Double) {
        switch self {
        case .opus: (4, 0.20, 20, 5)
        case .sonnet: (2, 0.10, 10, 2.50)
        case .haiku: (0.10, 0.01, 0.50, 0.125)
        case .carbon: (4, 0.20, 20, 4)
        case .helium: (1.50, 0.075, 7.50, 1.50)
        }
    }

    /// In dollars.
    public func cost(of usage: ModelUsage) -> Double {
        let cached = min(usage.cached, usage.input)
        let written = min(usage.written, usage.input - cached)
        let total = Double(usage.input - cached - written) * prices.input + Double(cached) * prices.cached
            + Double(written) * prices.written
            + Double(usage.output) * prices.output
        return total / 1_000_000
    }
}
