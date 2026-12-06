//
// AutonomousAgent.swift
// VisionClaw - Autonomous agent core for EDITH
// Parses user intent, plans tasks, and executes them across VPS, Thor, Agent 0, Agent IS, git, and databases.
//

import Foundation
import SwiftUI

/// The type of autonomous task EDITH can execute
public enum AutonomousTaskType: String, CaseIterable, Codable {
  case vpsCommand       = "vps_command"       // Run SSH command on VPS
  case databaseCheck    = "database_check"    // Check database connectivity & run query
  case gitOperation     = "git_operation"     // Clone, pull, commit, push
  case fileOperation    = "file_operation"    // Read, write, delete files
  case agentZero        = "agent_zero"        // Delegate to Thor Agent 0
  case agentIS          = "agent_is"          // Delegate to Thor Agent IS
  case thorVision       = "thor_vision"       // Analyze image via Thor YOLO/VLM
  case thorChat         = "thor_chat"         // Conversational query via Thor LLM
  case systemInfo       = "system_info"       // Get system diagnostics
  case custom           = "custom"            // Free-form task
}

/// Safety level determines whether user approval is required
public enum SafetyLevel: String, Codable {
  case safe       = "safe"        // Read-only, no side effects
  case moderate   = "moderate"    // Write operations, non-destructive
  case dangerous  = "dangerous"   // Destructive, requires explicit approval
  case critical   = "critical"    // System-level, requires explicit + delayed approval
}

/// An individual step in an autonomous task plan
public struct AutonomousTaskStep: Identifiable, Codable {
  public let id: UUID
  public let type: AutonomousTaskType
  public let description: String
  public let command: String?        // The actual command to execute
  public let parameters: [String: String]  // Additional parameters
  public let safetyLevel: SafetyLevel
  public let dependsOn: [UUID]       // Step IDs that must complete first
  public var status: TaskStepStatus
  public var result: String?
  public var error: String?
  public var startedAt: Date?
  public var completedAt: Date?

  public enum TaskStepStatus: String, Codable {
    case pending = "pending"
    case running = "running"
    case completed = "completed"
    case failed = "failed"
    case skipped = "skipped"
    case awaitingApproval = "awaiting_approval"
  }

  public init(
    id: UUID = UUID(),
    type: AutonomousTaskType,
    description: String,
    command: String? = nil,
    parameters: [String: String] = [:],
    safetyLevel: SafetyLevel = .safe,
    dependsOn: [UUID] = [],
    status: TaskStepStatus = .pending,
    result: String? = nil,
    error: String? = nil,
    startedAt: Date? = nil,
    completedAt: Date? = nil
  ) {
    self.id = id
    self.type = type
    self.description = description
    self.command = command
    self.parameters = parameters
    self.safetyLevel = safetyLevel
    self.dependsOn = dependsOn
    self.status = status
    self.result = result
    self.error = error
    self.startedAt = startedAt
    self.completedAt = completedAt
  }
}

/// A complete autonomous task with multiple steps
public struct AutonomousTask: Identifiable, Codable {
  public let id: UUID
  public let userQuery: String
  public let parsedIntent: String
  public let steps: [AutonomousTaskStep]
  public var status: TaskStatus
  public var createdAt: Date
  public var startedAt: Date?
  public var completedAt: Date?
  public var overallResult: String?
  public var requiresApproval: Bool
  public var approvedAt: Date?

  public enum TaskStatus: String, Codable {
    case planned = "planned"
    case awaitingApproval = "awaiting_approval"
    case running = "running"
    case completed = "completed"
    case failed = "failed"
    case cancelled = "cancelled"
  }

  public init(
    id: UUID = UUID(),
    userQuery: String,
    parsedIntent: String,
    steps: [AutonomousTaskStep],
    status: TaskStatus = .planned,
    createdAt: Date = Date(),
    startedAt: Date? = nil,
    completedAt: Date? = nil,
    overallResult: String? = nil,
    requiresApproval: Bool = false,
    approvedAt: Date? = nil
  ) {
    self.id = id
    self.userQuery = userQuery
    self.parsedIntent = parsedIntent
    self.steps = steps
    self.status = status
    self.createdAt = createdAt
    self.startedAt = startedAt
    self.completedAt = completedAt
    self.overallResult = overallResult
    self.requiresApproval = requiresApproval
    self.approvedAt = approvedAt
  }
}

/// Approval decision for a task
public enum ApprovalDecision: String {
  case approve = "approve"
  case deny = "deny"
  case approveAll = "approve_all"
}

/// The AutonomousAgent is the brain of EDITH's autonomous mode.
/// It parses user queries into tasks, plans execution steps, and coordinates
/// with the TaskExecutor to carry them out.
@MainActor
public final class AutonomousAgent: NSObject, ObservableObject {
  public static let shared = AutonomousAgent()

  @Published public var isAutonomousModeEnabled = false
  @Published public var currentTask: AutonomousTask?
  @Published public var taskHistory: [AutonomousTask] = []
  @Published public var isExecuting = false
  @Published public var agentStatus: String = "Idle"
  @Published public var pendingApprovalTask: AutonomousTask?

  // Safety settings
  @Published public var requireApprovalForModerate = true
  @Published public var requireApprovalForDangerous = true
  @Published public var requireApprovalForCritical = true

  // Connections
  public var vpsConnector: VPSConnector?
  public var databaseChecker: DatabaseChecker?
  public var gitOperator: GitOperator?
  public var taskExecutor: TaskExecutor?

  private var isInitialized = false
  private var wakeWordHandler: (() -> Void)?

  private override init() {
    super.init()
  }

  // MARK: - Initialization

  public func initialize(
    vpsHost: String? = nil,
    vpsPort: Int = 22,
    vpsUsername: String? = nil,
    vpsAuthMethod: VPSAuthMethod = .password(""),
    databaseChecker: DatabaseChecker? = nil,
    gitOperator: GitOperator? = nil
  ) {
    self.vpsConnector = VPSConnector(host: vpsHost ?? "", port: vpsPort, username: vpsUsername ?? "", authMethod: vpsAuthMethod)
    self.databaseChecker = databaseChecker ?? DatabaseChecker()
    self.gitOperator = gitOperator ?? GitOperator()
    self.taskExecutor = TaskExecutor(
      vpsConnector: self.vpsConnector!,
      databaseChecker: self.databaseChecker!,
      gitOperator: self.gitOperator!,
      agent: self
    )
    isInitialized = true
    agentStatus = "Initialized"
    NSLog("[AutonomousAgent] Initialized with VPS, DB, Git, and TaskExecutor")
  }

  // MARK: - Wake word integration

  public func setWakeWordHandler(_ handler: @escaping () -> Void) {
    self.wakeWordHandler = handler
  }

  public func handleWakeWordDetected() {
    guard isAutonomousModeEnabled else {
      NSLog("[AutonomousAgent] Wake word detected but autonomous mode is disabled")
      return
    }
    wakeWordHandler?()
    agentStatus = "Wake word detected - listening for command"
  }

  // MARK: - Enable / Disable autonomous mode

  public func enableAutonomousMode() {
    isAutonomousModeEnabled = true
    agentStatus = "Autonomous mode enabled"
    NSLog("[AutonomousAgent] Autonomous mode enabled")
  }

  public func disableAutonomousMode() {
    isAutonomousModeEnabled = false
    agentStatus = "Autonomous mode disabled"
    currentTask = nil
    pendingApprovalTask = nil
    NSLog("[AutonomousAgent] Autonomous mode disabled")
  }

  // MARK: - Process user query into autonomous task

  /// Given a user query, parse intent and generate a task plan.
  /// Returns the planned task for approval/execution.
  public func processUserQuery(_ query: String, imageBase64: String? = nil) async -> AutonomousTask {
    agentStatus = "Parsing intent..."
    NSLog("[AutonomousAgent] Processing query: %@", query)

    // Use Thor LLM to parse intent into a structured plan
    let plan = await parseIntentWithThor(query: query, imageBase64: imageBase64)

    let task = AutonomousTask(
      userQuery: query,
      parsedIntent: plan.parsedIntent,
      steps: plan.steps,
      status: plan.requiresApproval ? .awaitingApproval : .planned,
      requiresApproval: plan.requiresApproval
    )

    currentTask = task

    if plan.requiresApproval {
      pendingApprovalTask = task
      agentStatus = "Task planned - awaiting your approval"
    } else {
      agentStatus = "Task planned - ready to execute"
    }

    return task
  }

  private func parseIntentWithThor(query: String, imageBase64: String?) async -> (parsedIntent: String, steps: [AutonomousTaskStep], requiresApproval: Bool) {
    // Build messages for Thor to parse the intent
    var messages: [[String: String]] = [
      ["role": "system", "content": """
      You are EDITH's intent parser. Analyze the user's query and produce a structured task plan.
      
      Available task types:
      - vps_command: Run SSH commands on VPS (e.g. "restart nginx", "check disk space", "deploy app")
      - database_check: Check database connectivity and run queries (e.g. "check if PostgreSQL is running", "query users table")
      - git_operation: Git clone, pull, commit, push (e.g. "clone this repo", "push changes")
      - file_operation: Read, write, delete files
      - agent_zero: Delegate to Thor Agent 0 for complex multi-step tasks
      - agent_is: Delegate to Thor Agent IS for information synthesis
      - thor_vision: Analyze camera image via Thor YOLO/VLM
      - thor_chat: General conversation via Thor LLM
      - system_info: Get system diagnostics (CPU, memory, disk, network)
      - custom: Free-form task
      
      Safety levels:
      - safe: Read-only queries, no side effects (database SELECT, system info, vision analysis)
      - moderate: Write operations (file write, git commit, VPS service restart)
      - dangerous: Destructive operations (DELETE, DROP TABLE, rm -rf, sudo)
      - critical: System-level (reboot, shutdown, kernel changes)
      
      Return a JSON object with:
      - "parsedIntent": brief description of what the user wants
      - "steps": array of {type, description, command, parameters, safetyLevel, dependsOn}
      - "requiresApproval": boolean (true if any step is moderate/dangerous/critical)
      
      Be practical. Break complex requests into sequential steps. If the user asks to "fix an issue in this cup" (referring to code/bug), plan: 1) clone repo, 2) inspect code, 3) fix bug, 4) test, 5) commit.
      """]
    ]

    if let imageBase64 = imageBase64 {
      messages.append([
        "role": "user",
        "content": "\(query) [IMAGE_ATTACHED: \(imageBase64.prefix(50))...]"
      ])
    } else {
      messages.append(["role": "user", "content": query])
    }

    // Ask Thor to parse the intent
    do {
      let (response, _) = try await ThorVisionClient.shared.askThorConversationWithAudio(
        messages: messages,
        image: nil
      )
      return parseThorPlanResponse(response)
    } catch {
      NSLog("[AutonomousAgent] Thor intent parsing failed: %@", error.localizedDescription)
      // Fallback: simple heuristic parsing
      return fallbackIntentParsing(query: query)
    }
  }

  private func parseThorPlanResponse(_ response: String) -> (parsedIntent: String, steps: [AutonomousTaskStep], requiresApproval: Bool) {
    // Try to extract JSON from Thor's response
    guard let jsonStart = response.firstIndex(of: "{"),
          let jsonEnd = response.lastIndex(of: "}") else {
      return fallbackIntentParsing(query: response)
    }

    let jsonString = String(response[jsonStart...jsonEnd])
    guard let data = jsonString.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return fallbackIntentParsing(query: response)
    }

    let parsedIntent = json["parsedIntent"] as? String ?? "User request"
    let requiresApproval = json["requiresApproval"] as? Bool ?? false

    var steps: [AutonomousTaskStep] = []
    if let stepsArray = json["steps"] as? [[String: Any]] {
      for stepDict in stepsArray {
        let typeRaw = stepDict["type"] as? String ?? "custom"
        let type = AutonomousTaskType(rawValue: typeRaw) ?? .custom
        let description = stepDict["description"] as? String ?? ""
        let command = stepDict["command"] as? String
        let parameters = stepDict["parameters"] as? [String: String] ?? [:]
        let safetyRaw = stepDict["safetyLevel"] as? String ?? "safe"
        let safetyLevel = SafetyLevel(rawValue: safetyRaw) ?? .safe
        let dependsOnRaw = stepDict["dependsOn"] as? [String] ?? []
        let dependsOn = dependsOnRaw.compactMap { UUID(uuidString: $0) }

        let step = AutonomousTaskStep(
          type: type,
          description: description,
          command: command,
          parameters: parameters,
          safetyLevel: safetyLevel,
          dependsOn: dependsOn,
          status: .pending
        )
        steps.append(step)
      }
    }

    if steps.isEmpty {
      steps.append(AutonomousTaskStep(
        type: .thorChat,
        description: "Respond to user query",
        command: response,
        safetyLevel: .safe
      ))
    }

    return (parsedIntent, steps, requiresApproval)
  }

  private func fallbackIntentParsing(query: String) -> (parsedIntent: String, steps: [AutonomousTaskStep], requiresApproval: Bool) {
    let lower = query.lowercased()
    var steps: [AutonomousTaskStep] = []
    var requiresApproval = false

    if lower.contains("clone") || lower.contains("git") || lower.contains("repo") {
      steps.append(AutonomousTaskStep(
        type: .gitOperation,
        description: "Git clone repository",
        command: "git clone",
        safetyLevel: .safe
      ))
      requiresApproval = false
    } else if lower.contains("database") || lower.contains("sql") || lower.contains("postgres") || lower.contains("mysql") {
      steps.append(AutonomousTaskStep(
        type: .databaseCheck,
        description: "Check database connectivity",
        command: "SELECT 1",
        safetyLevel: .safe
      ))
    } else if lower.contains("vps") || lower.contains("ssh") || lower.contains("server") || lower.contains("restart") || lower.contains("deploy") {
      let safety: SafetyLevel = lower.contains("restart") || lower.contains("deploy") ? .moderate : .safe
      if safety == .moderate { requiresApproval = true }
      steps.append(AutonomousTaskStep(
        type: .vpsCommand,
        description: "Run VPS command",
        command: query,
        safetyLevel: safety
      ))
    } else if lower.contains("fix") || lower.contains("bug") || lower.contains("issue") {
      steps.append(AutonomousTaskStep(
        type: .agentZero,
        description: "Delegate bug fix to Agent 0",
        command: query,
        safetyLevel: .moderate
      ))
      requiresApproval = true
    } else {
      steps.append(AutonomousTaskStep(
        type: .thorChat,
        description: "General query via Thor",
        command: query,
        safetyLevel: .safe
      ))
    }

    return ("Fallback parsing of: \(query)", steps, requiresApproval)
  }

  // MARK: - Approval

  public func approveTask(_ task: AutonomousTask, decision: ApprovalDecision) {
    guard task.id == pendingApprovalTask?.id else { return }
    var mutableTask = task

    switch decision {
    case .approve, .approveAll:
      mutableTask.approvedAt = Date()
      if decision == .approveAll {
        // Mark all steps as approved
      }
      pendingApprovalTask = nil
      agentStatus = "Task approved - executing"
      Task {
        await executeTask(mutableTask)
      }
    case .deny:
      mutableTask.status = .cancelled
      pendingApprovalTask = nil
      agentStatus = "Task cancelled by user"
      taskHistory.append(mutableTask)
      currentTask = nil
    }
  }

  // MARK: - Execute

  public func executeTask(_ task: AutonomousTask) async {
    guard isInitialized, let executor = taskExecutor else {
      NSLog("[AutonomousAgent] Not initialized - cannot execute")
      return
    }

    var mutableTask = task
    currentTask = mutableTask
    isExecuting = true
    agentStatus = "Executing task..."

    do {
      try await executor.execute(mutableTask)
      mutableTask.status = .completed
      mutableTask.completedAt = Date()
      agentStatus = "Task completed"
      taskHistory.append(mutableTask)
    } catch {
      mutableTask.status = .failed
      mutableTask.completedAt = Date()
      agentStatus = "Task failed: \(error.localizedDescription)"
      taskHistory.append(mutableTask)
    }

    isExecuting = false
    currentTask = nil
  }

  public func cancelCurrentTask() {
    isExecuting = false
    if let task = currentTask {
      var mutableTask = task
      mutableTask.status = .cancelled
      taskHistory.append(mutableTask)
    }
    currentTask = nil
    agentStatus = "Idle"
  }
}
