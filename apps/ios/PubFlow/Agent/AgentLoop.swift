import Foundation
import PiSwiftAgent
import PiSwiftAI

// The publishing agent's model loop, shared by every OneFlow that publishes: pi's agent loop (PiSwiftAgent from
// xibbon/PiSwift, MIT, a Swift port of pi-mono's pi-agent-core) with PiSwiftAI's providers. After Poki's
// native/ios-app/Poki/Chat/PiLoop.swift; what is Poki's own (its providers, PokiCore's answer type, the chat bubbles)
// is left out, and the tools come in from outside: PokiCore's look / do on iPhone and iPad (Device/Publisher/
// PhoneAgent.swift), a browser's on the Mac. Nothing here knows which platform or app it drives.

/// One tool as the model sees it, with what runs when the model calls it.
struct AgentToolSpec: @unchecked Sendable {
    var name: String
    var description: String
    /// JSON Schema of the arguments, as a JSON object.
    var schema: [String: Any]
    /// Gets the model's arguments as JSON text.
    var run: @Sendable (_ arguments: String) async -> AgentAnswer
}

/// What a tool gives back to the model: text, a picture of the screen, whether it failed, and whether the task ends
/// with it (no further model turn follows this answer).
struct AgentAnswer: Sendable {
    var text: String
    var jpeg: Data?
    var isError: Bool
    var ends: Bool

    init(text: String, jpeg: Data? = nil, isError: Bool = false, ends: Bool = false) {
        self.text = text
        self.jpeg = jpeg
        self.isError = isError
        self.ends = ends
    }
}

/// One tool call as it went, for the run's record and the progress line.
struct AgentStep: Sendable {
    var turn: Int
    var tool: String
    var arguments: String
    var answer: String
    var isError: Bool
    var seconds: Double
}

/// The model the loop talks to and how it signs in: OneFlow's choice in 设置 → 模型 (AgentModels), or a test's.
struct AgentBrain: Sendable {
    var model: Model
    var thinking: PiSwiftAgent.ThinkingLevel
    /// The credential for each request, read anew every time so a refreshed sign-in is used at once.
    var credential: @Sendable () async -> String?
    /// Replaces the provider (tests: a scripted model or a paired Mac answering).
    var stream: StreamFn?

    init(model: Model, thinking: PiSwiftAgent.ThinkingLevel = .low, credential: @escaping @Sendable () async -> String?, stream: StreamFn? = nil) {
        self.model = model
        self.thinking = thinking
        self.credential = credential
        self.stream = stream
    }
}

@MainActor
final class AgentLoop {
    enum Outcome: Equatable { case done, stopped, overTurns, failed(String) }

    let brain: AgentBrain
    private let agent: Agent
    private let gate = StopGate()
    private let turns = Counter()

    var messages: [AgentMessage] { agent.state.messages }

    /// `onStep` hears every tool call once it is answered, on the main actor.
    init(brain: AgentBrain, tools: [AgentToolSpec], onStep: @escaping @MainActor (AgentStep) -> Void = { _ in }) {
        self.brain = brain
        let gate = self.gate
        let turns = self.turns
        let agentTools = tools.map { spec in
            AgentTool(label: spec.name, name: spec.name, description: spec.description,
                      parameters: spec.schema.mapValues { AnyCodable($0) }) { _, params, _, _ in
                if gate.stopped { return Self.result(AgentAnswer(text: "Task stopped. Action not executed.", isError: true)) }
                let arguments = (try? JSONEncoder().encode(params)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let began = Date()
                let answer = await spec.run(arguments)
                let step = AgentStep(turn: turns.value, tool: spec.name, arguments: arguments, answer: answer.text,
                                     isError: answer.isError, seconds: Date().timeIntervalSince(began))
                await MainActor.run { onStep(step) }
                return Self.result(answer)
            }
        }
        let credential = brain.credential
        agent = Agent(AgentOptions(
            initialState: AgentState(model: brain.model, thinkingLevel: brain.thinking, tools: agentTools, messages: []),
            transformContext: { messages, _ in Self.recentPictures(messages) },
            streamFn: brain.stream,
            getApiKey: { _ in await credential() },
            toolExecution: .sequential
        ))
    }

    /// The task under these instructions, then pi's loop until the model answers without tools, a tool's answer ends
    /// the task, `stop()`, or `maxTurns` model turns. `onText` gets each finished text block the model writes.
    func run(_ task: String, instructions: String, images: [Data] = [], maxTurns: Int,
             onText: @escaping @MainActor (String) -> Void = { _ in }) async -> Outcome {
        gate.reset()
        turns.reset()
        use(instructions)
        let failure = Box()
        let agent = self.agent
        let gate = self.gate
        let turns = self.turns
        let unsubscribe = agent.subscribe { event, _ in
            switch event {
            case .turnStart:
                if turns.increment() > maxTurns { gate.overTurns(); agent.abort() }
            case .messageEnd(.assistant(let reply)):
                if reply.stopReason == .error { failure.set(reply.errorMessage ?? "") }
                let texts = reply.content.compactMap { block -> String? in
                    guard case .text(let content) = block else { return nil }
                    let text = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
                if !texts.isEmpty { await MainActor.run { texts.forEach(onText) } }
            default: break
            }
        }
        defer { unsubscribe() }
        do {
            try await agent.prompt(task, images: images.map { ImageContent(data: $0.base64EncodedString(), mimeType: "image/jpeg") })
        } catch {
            failure.set(error.localizedDescription)
        }
        // A turn lost on the way is asked again: its reply is dropped (no tool of it ran) and the loop goes on from the
        // last tool answer, the page as it is.
        var retried = 0
        while !gate.stopped, let message = failure.value, Self.lostOnTheWay(message), retried < Self.retries {
            retried += 1
            _ = agent.dropTrailingErroredAssistant()
            failure.clear()
            try? await Task.sleep(for: .seconds(retried == 1 ? 5 : 20))
            if gate.stopped { break }
            do { try await agent.continue() } catch { failure.set(error.localizedDescription) }
        }
        if gate.stopped { return gate.wasOverTurns ? .overTurns : .stopped }
        if let message = failure.value {
            _ = agent.dropTrailingErroredAssistant()
            return .failed(AgentModels.explained(message))
        }
        return .done
    }

    /// Model turns taken in the last run.
    var turnCount: Int { turns.value }

    /// Turns asked again in one run.
    static let retries = 2

    nonisolated static func lostOnTheWay(_ message: String) -> Bool {
        let m = message.lowercased()
        if ["429", "rate", "quota", "usage limit", "usage_limit", "401", "403", "unauthorized", "invalid"].contains(where: m.contains) {
            return false
        }
        if ["reconciliation_required", "could not be confirmed", "network error", "网络连接", "timed out", "超时", "bad gateway",
            "service unavailable", "gateway timeout", "overloaded", "server_error", "connection"].contains(where: m.contains) {
            return true
        }
        return m.range(of: #"\b50[0234]\b"#, options: .regularExpression) != nil
    }

    /// Ends the task after the step under way: nothing more is sent to the device or the model.
    func stop() {
        gate.stop()
        agent.abort()
    }

    /// The leading system message holds the instructions and declares the tools (as PiLoop keeps it).
    private func use(_ instructions: String) {
        var messages = agent.messages
        if case .system(var system)? = messages.first {
            system.content = .text(instructions)
            messages[0] = .system(system)
        } else if let system = createInitialSystemMessage(instructions, nil) {
            messages.insert(.system(system), at: 0)
        }
        agent.messages = messages
    }

    /// Pictures of the screen go to the model from the last `keep` tool answers only; older answers keep their text (the
    /// elements, what was done). A run of forty steps would otherwise send forty screenshots every turn.
    nonisolated static func recentPictures(_ messages: [AgentMessage], keep: Int = 2) -> [AgentMessage] {
        var seen = 0
        return messages.reversed().map { message -> AgentMessage in
            guard case .toolResult(var result) = message, result.content.contains(where: { if case .image = $0 { true } else { false } }) else { return message }
            seen += 1
            guard seen > keep else { return message }
            result.content = result.content.filter { if case .image = $0 { false } else { true } }
            return .toolResult(result)
        }.reversed()
    }

    private nonisolated static func result(_ answer: AgentAnswer) -> AgentToolResult {
        var content: [ContentBlock] = [.text(TextContent(text: answer.text))]
        if let jpeg = answer.jpeg { content.append(.image(ImageContent(data: jpeg.base64EncodedString(), mimeType: "image/jpeg"))) }
        return AgentToolResult(content: content, terminate: answer.ends ? true : nil, isError: answer.isError)
    }
}

/// Set by stop() or the turn limit, read by the tools.
private final class StopGate: @unchecked Sendable {
    private let lock = NSLock()
    private var stop_ = false, over = false
    func reset() { lock.withLock { stop_ = false; over = false } }
    func stop() { lock.withLock { stop_ = true } }
    func overTurns() { lock.withLock { stop_ = true; over = true } }
    var stopped: Bool { lock.withLock { stop_ } }
    var wasOverTurns: Bool { lock.withLock { over } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() -> Int { lock.withLock { n += 1; return n } }
    func reset() { lock.withLock { n = 0 } }
    var value: Int { lock.withLock { n } }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func set(_ value: String) { lock.withLock { if text == nil { text = value } } }
    func clear() { lock.withLock { text = nil } }
    var value: String? { lock.withLock { text } }
}
