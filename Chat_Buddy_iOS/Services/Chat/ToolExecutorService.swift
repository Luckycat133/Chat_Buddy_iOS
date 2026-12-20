import Foundation

// MARK: - Tool Protocol

/// A pluggable tool that a Task Agent AI can invoke during a conversation.
protocol AITool: Sendable {
    var name: String { get }
    var description: String { get }
    /// Execute the tool and return a result string.
    func execute(arguments: String) async throws -> String
}

// MARK: - Web Search Tool (DuckDuckGo Instant Answer API — free, no key required)

struct WebSearchTool: AITool {
    let name = "web_search"
    let description = "Search the web for up-to-date information. Use when asked about current events, facts, or anything requiring fresh data. Arguments: plain search query string."

    private static let allowedHost = "api.duckduckgo.com"
    private static let maxResponseBytes = 1_048_576 // 1 MB cap
    private static let requestTimeout: TimeInterval = 15

    private let session: URLSession
    private let ownsSession: Bool

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.requestTimeout
            config.timeoutIntervalForResource = Self.requestTimeout * 2
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
            self.ownsSession = true
        }
    }

    func execute(arguments: String) async throws -> String {
        defer {
            if ownsSession {
                session.invalidateAndCancel()
            }
        }
        let query = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "No query provided." }

        // DuckDuckGo Instant Answer API — free, no auth
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.allowedHost
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "no_html", value: "1"),
            URLQueryItem(name: "skip_disambig", value: "1"),
        ]
        guard let url = components.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == Self.allowedHost else {
            return "Invalid search query."
        }

        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "GET"

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            return "Search service temporarily unavailable."
        }

        if httpResponse.expectedContentLength > Self.maxResponseBytes {
            return "Search response exceeded size limit."
        }

        let initialCapacity = httpResponse.expectedContentLength > 0
            ? min(Int(httpResponse.expectedContentLength), Self.maxResponseBytes)
            : 65_536
        var data = Data()
        data.reserveCapacity(initialCapacity)

        let chunkSize = 16_384
        var chunk = Data()
        chunk.reserveCapacity(chunkSize)
        var iterator = asyncBytes.makeAsyncIterator()
        while let byte = try await iterator.next() {
            try Task.checkCancellation()
            let projectedBytes = data.count + chunk.count + 1
            guard projectedBytes <= Self.maxResponseBytes else {
                return "Search response exceeded size limit."
            }
            chunk.append(byte)
            if chunk.count == chunkSize {
                data.append(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            try Task.checkCancellation()
            guard data.count + chunk.count <= Self.maxResponseBytes else {
                return "Search response exceeded size limit."
            }
            data.append(chunk)
        }

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(DDGResponse.self, from: data)
        return decoded.summary
    }

    // MARK: - DDG Response Model

    private struct DDGResponse: Decodable {
        let abstractText: String
        let abstractURL: String
        let relatedTopics: [RelatedTopic]

        enum CodingKeys: String, CodingKey {
            case abstractText = "AbstractText"
            case abstractURL = "AbstractURL"
            case relatedTopics = "RelatedTopics"
        }

        struct RelatedTopic: Decodable {
            let text: String?
            enum CodingKeys: String, CodingKey { case text = "Text" }
        }

        /// Returns a compact summary string for injection into the AI context.
        var summary: String {
            var parts: [String] = []

            if !abstractText.isEmpty {
                parts.append(abstractText)
                if !abstractURL.isEmpty { parts.append("Source: \(abstractURL)") }
            }

            // Pull up to 3 related snippets
            let snippets = relatedTopics
                .compactMap { $0.text }
                .filter { !$0.isEmpty }
                .prefix(3)
            if !snippets.isEmpty {
                parts.append("Related:")
                parts.append(contentsOf: snippets.map { "• \($0)" })
            }

            return parts.isEmpty ? "No results found for the query." : parts.joined(separator: "\n")
        }
    }
}

// MARK: - Tool Executor Service

/// Manages registered tools and drives the ReAct (Reason + Act) loop for Task Agents.
///
/// Flow:
/// 1. User sends a message to a Task Agent.
/// 2. AI responds with `[TOOL: web_search]query goes here[/TOOL]`.
/// 3. `ToolExecutorService` intercepts, executes the tool, injects the result.
/// 4. AI produces the final answer with the tool result in context.
@Observable final class ToolExecutorService {

    private var tools: [String: any AITool] = [:]
    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`.
    /// Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` this type gets an isolated
    /// deinit, so releasing it off the main actor frees the instance twice.
    nonisolated deinit {}

    init() {
        register(WebSearchTool())
    }

    func register(_ tool: any AITool) {
        tools[tool.name] = tool
    }

    // MARK: - ReAct Loop

    struct ToolExecution {
        let toolName: String
        let arguments: String
        let result: String
        let isError: Bool
    }

    /// Parses `[TOOL: name]args[/TOOL]` blocks from raw AI text,
    /// executes each tool, and returns both the cleaned text and execution records.
    func processResponse(_ raw: String) async -> (cleaned: String, executions: [ToolExecution]) {
        var cleaned = raw
        var executions: [ToolExecution] = []

        let openTag = "[TOOL:"
        let closeTag = "[/TOOL]"

        while let openRange = cleaned.range(of: openTag) {
            // Parse tool name from opening tag: [TOOL: tool_name]
            guard let tagClose = cleaned.range(of: "]", range: openRange.upperBound..<cleaned.endIndex),
                  let contentClose = cleaned.range(of: closeTag, range: tagClose.upperBound..<cleaned.endIndex)
            else { break }

            let toolName = String(cleaned[openRange.upperBound..<tagClose.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let arguments = String(cleaned[tagClose.upperBound..<contentClose.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Execute the tool
            var result = ""
            var isError = false
            if let tool = tools[toolName] {
                do {
                    result = try await tool.execute(arguments: arguments)
                } catch {
                    result = "Tool error: \(error.localizedDescription)"
                    isError = true
                }
            } else {
                result = "Unknown tool: \(toolName)"
                isError = true
            }

            executions.append(ToolExecution(toolName: toolName, arguments: arguments, result: result, isError: isError))

            // Replace the entire [TOOL:...][/TOOL] block with the result placeholder
            let fullRange = openRange.lowerBound..<cleaned.index(contentClose.upperBound, offsetBy: 0)
            cleaned.replaceSubrange(fullRange, with: "[Tool result: \(result)]")
        }

        return (cleaned, executions)
    }

    /// Returns true when `personaId` belongs to a Task Agent persona.
    static func shouldUseTool(for persona: Persona) -> Bool {
        persona.agentType == .taskSpecialist
    }
}
