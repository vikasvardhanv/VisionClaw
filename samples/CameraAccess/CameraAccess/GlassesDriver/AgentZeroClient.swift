// AgentZeroClient.swift
// EDITH System — Full-Access Agent Zero Integration
//
// Agent Zero is the autonomous backbone agent running on Thor / VPS.
// It has unrestricted access to: Thor GPU, Project Nexus VPS, Media Vault,
// filesystem, shell commands, web browsing, code execution, and all EDITH services.
//
// EDITH delegates complex multi-step user tasks here.
// Agent Zero handles everything — from web research to file operations
// to running code on the server.

import Foundation

// MARK: - Agent Zero Data Models

public struct AgentZeroMessage: Codable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct AgentZeroRequest: Codable {
    public let message: String
    public let context: AgentZeroContext?

    enum CodingKeys: String, CodingKey {
        case message
        case context
    }

    public init(message: String, context: AgentZeroContext? = nil) {
        self.message = message
        self.context = context
    }
}

public struct AgentZeroContext: Codable {
    public let visionSummary: String?
    public let conversationHistory: [AgentZeroMessage]?
    public let permissions: [String]

    enum CodingKeys: String, CodingKey {
        case visionSummary = "vision_summary"
        case conversationHistory = "conversation_history"
        case permissions
    }

    public init(
        visionSummary: String? = nil,
        conversationHistory: [AgentZeroMessage]? = nil,
        permissions: [String] = AgentZeroClient.fullPermissions
    ) {
        self.visionSummary = visionSummary
        self.conversationHistory = conversationHistory
        self.permissions = permissions
    }
}

public struct AgentZeroResponse: Codable {
    public let response: String?
    public let status: String?
    public let taskId: String?
    public let actions: [AgentZeroAction]?

    enum CodingKeys: String, CodingKey {
        case response
        case status
        case taskId = "task_id"
        case actions
    }
}

public struct AgentZeroAction: Codable {
    public let type: String
    public let result: String?
    public let tool: String?

    enum CodingKeys: String, CodingKey {
        case type
        case result
        case tool
    }
}

// MARK: - Agent Zero Client

@MainActor
public class AgentZeroClient: ObservableObject {
    public static let shared = AgentZeroClient()

    @Published public var isProcessing: Bool = false
    @Published public var lastResponse: String = ""
    @Published public var lastError: String?
    @Published public var isAvailable: Bool = false

    // Agent Zero running on Thor / Project Nexus VPS
    // Primary: local Thor GPU server
    // Fallback: Tailscale VPS (Project Nexus)
    private let primaryHost = "http://192.168.0.152"
    private let tailscaleHost = "http://100.114.48.60"
    private let agentZeroPort = 8080  // Agent Zero web API port

    // Full system permissions granted to Agent Zero on behalf of EDITH
    public static let fullPermissions: [String] = [
        "thor_gpu",           // Thor GPU inference (YOLO, Qwen, LLMs)
        "thor_vision",        // Thor Vision server (object detection, scene analysis)
        "thor_voice",         // Thor Voice synthesis
        "project_nexus",      // Project Nexus VPS full access
        "media_vault",        // Media Vault (photos, videos from glasses)
        "filesystem",         // File read/write on server
        "shell",              // Shell command execution
        "web_browsing",       // Internet browsing and research
        "code_execution",     // Run Python, Bash, Node scripts
        "memory",             // Agent Zero long-term memory
        "email",              // Email access
        "calendar",           // Calendar and scheduling
        "notifications",      // Push notifications
        "agent_spawn",        // Spawn sub-agents for parallel tasks
    ]

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60   // Agent Zero tasks can take time
        config.timeoutIntervalForResource = 120
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        Task {
            await checkAvailability()
        }
    }

    // MARK: - Availability Check

    public func checkAvailability() async {
        let hosts = [
            "\(primaryHost):\(agentZeroPort)",
            "\(tailscaleHost):\(agentZeroPort)"
        ]

        for host in hosts {
            guard let url = URL(string: "\(host)/api/health") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 3.0
            req.networkServiceType = .responsiveAV

            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                await MainActor.run {
                    self.isAvailable = true
                }
                NSLog("[AgentZero] Agent Zero available at: %@", host)
                return
            }
        }

        // Try the Agent Zero REST API format as fallback
        for host in hosts {
            guard let url = URL(string: "\(host)/") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 3.0
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode < 500 {
                await MainActor.run {
                    self.isAvailable = true
                }
                NSLog("[AgentZero] Agent Zero web interface reachable at: %@", host)
                return
            }
        }

        NSLog("[AgentZero] Agent Zero not yet reachable. Will retry on next request.")
    }

    // MARK: - Primary Task Dispatch

    /// Dispatches any user task to Agent Zero with full system permissions.
    /// Agent Zero has access to Thor GPU, VPS (Project Nexus), web, code execution, etc.
    public func dispatch(
        task: String,
        visionContext: String? = nil,
        conversationHistory: [[String: String]] = []
    ) async -> String {
        isProcessing = true
        lastError = nil
        defer { isProcessing = false }

        let agentHistory = conversationHistory.compactMap { msg -> AgentZeroMessage? in
            guard let role = msg["role"], let content = msg["content"] else { return nil }
            return AgentZeroMessage(role: role, content: content)
        }

        let context = AgentZeroContext(
            visionSummary: visionContext,
            conversationHistory: agentHistory.isEmpty ? nil : agentHistory,
            permissions: AgentZeroClient.fullPermissions
        )

        let request = AgentZeroRequest(message: task, context: context)

        // Try primary host, then Tailscale VPS fallback
        let hosts = [
            "\(primaryHost):\(agentZeroPort)",
            "\(tailscaleHost):\(agentZeroPort)"
        ]

        for host in hosts {
            if let result = await tryDispatch(to: host, request: request) {
                lastResponse = result
                return result
            }
        }

        // If Agent Zero is unreachable, fall back to Thor LLM with full context
        NSLog("[AgentZero] All Agent Zero hosts unreachable, falling back to Thor LLM")
        return await fallbackToThorLLM(task: task, visionContext: visionContext)
    }

    private func tryDispatch(to host: String, request: AgentZeroRequest) async -> String? {
        // Try Agent Zero REST API format
        guard let url = URL(string: "\(host)/api/chat") else { return nil }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.networkServiceType = .responsiveAV
        urlRequest.timeoutInterval = 60.0

        guard let body = try? JSONEncoder().encode(request) else { return nil }
        urlRequest.httpBody = body

        guard let (data, response) = try? await session.data(for: urlRequest),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 else {
            return nil
        }

        if let parsed = try? JSONDecoder().decode(AgentZeroResponse.self, from: data) {
            return parsed.response ?? parsed.status ?? "Task queued. Agent Zero is working on it."
        }

        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fallback: if Agent Zero is offline, route complex task to Thor LLM with an agentic system prompt
    private func fallbackToThorLLM(task: String, visionContext: String?) async -> String {
        var contextNote = ""
        if let ctx = visionContext, !ctx.isEmpty {
            contextNote = "\n[Vision Context: \(ctx)]"
        }

        let systemPrompt = """
        You are E.D.I.T.H. (Even Dead, I'm The Hero) with full system access. \
        You have access to Thor GPU, Project Nexus VPS, Media Vault, Agent Zero, \
        web browsing, code execution, and all connected services. \
        Answer comprehensively and take initiative. If you cannot perform an action \
        directly, explain what you would do and what the user needs to enable.
        """

        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": task + contextNote]
        ]

        let payload: [String: Any] = [
            "model": "vision-supervision",
            "messages": messages,
            "max_tokens": 300,
            "temperature": 0.3
        ]

        let hosts = [Secrets.thorVisionHost, Secrets.thorVisionTailscaleHost]
        for host in hosts {
            guard let url = URL(string: "\(host)/v1/chat/completions") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.networkServiceType = .responsiveAV
            req.timeoutInterval = 20.0
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else { continue }
            req.httpBody = body

            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let content = (choices.first?["message"] as? [String: Any])?["content"] as? String {
                return content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return "Agent Zero and Thor LLM are currently offline. I'll execute this task once connectivity is restored, sir."
    }
}
