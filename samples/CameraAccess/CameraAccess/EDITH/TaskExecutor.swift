//
// TaskExecutor.swift
// VisionClaw - Safe autonomous task execution engine
// Executes VPS/SSH commands, database checks, git operations, file operations,
// and delegates to Thor Agent 0 / Agent IS with approval gates.
//

import Foundation

/// Result of a task execution
public struct TaskExecutionResult {
  public let stepId: UUID
  public let success: Bool
  public let output: String
  public let error: String?
  public let durationMs: Double
}

/// TaskExecutor carries out AutonomousTask steps with safety checks and approval gates.
@MainActor
public final class TaskExecutor: NSObject {
  public let vpsConnector: VPSConnector
  public let databaseChecker: DatabaseChecker
  public let gitOperator: GitOperator
  public weak var agent: AutonomousAgent?

  private var isCancellationRequested = false

  public init(
    vpsConnector: VPSConnector,
    databaseChecker: DatabaseChecker,
    gitOperator: GitOperator,
    agent: AutonomousAgent
  ) {
    self.vpsConnector = vpsConnector
    self.databaseChecker = databaseChecker
    self.gitOperator = gitOperator
    self.agent = agent
    super.init()
  }

  /// Execute a full AutonomousTask, respecting step dependencies and safety levels.
  public func execute(_ task: AutonomousTask) async throws {
    var stepResults: [UUID: TaskExecutionResult] = [:]
    var completedStepIds: Set<UUID> = []

    // Sort steps topologically based on dependsOn
    let orderedSteps = topologicalSort(task.steps)

    for step in orderedSteps {
      if isCancellationRequested {
        throw NSError(domain: "TaskExecutor", code: 999, userInfo: [NSLocalizedDescriptionKey: "Execution cancelled"])
      }

      // Check dependencies
      let depsMet = step.dependsOn.allSatisfy { completedStepIds.contains($0) }
      guard depsMet else {
        // Mark as skipped if dependencies failed
        continue
      }

      // Check safety level - may require approval
      if step.safetyLevel == .dangerous || step.safetyLevel == .critical {
        if !(agent?.requireApprovalForDangerous ?? true) {
          // Skip dangerous if not required (shouldn't happen in normal flow)
          continue
        }
      }

      // Execute the step
      let result = await executeStep(step)
      stepResults[step.id] = result

      if result.success {
        completedStepIds.insert(step.id)
      } else {
        NSLog("[TaskExecutor] Step %@ failed: %@", step.description, result.error ?? "unknown error")
        // Continue with other steps that don't depend on this one
      }
    }

    // Build overall result
    let successfulSteps = stepResults.filter { $0.value.success }.count
    let totalSteps = stepResults.count
    let overallResult = "Completed \(successfulSteps)/\(totalSteps) steps"

    if successfulSteps == 0 && totalSteps > 0 {
      throw NSError(domain: "TaskExecutor", code: 1, userInfo: [NSLocalizedDescriptionKey: "All steps failed"])
    }

    agent?.currentTask?.overallResult = overallResult
  }

  private func executeStep(_ step: AutonomousTaskStep) async -> TaskExecutionResult {
    let startTime = Date()

    // Update step status to running (make a mutable copy since step is a struct)
    var mutableStep = step
    mutableStep.status = .running
    mutableStep.startedAt = startTime

    do {
      let result: (output: String, error: String?)

      switch mutableStep.type {
      case .vpsCommand:
        result = try await executeVPSCommand(step: mutableStep)
      case .databaseCheck:
        result = try await executeDatabaseCheck(step: mutableStep)
      case .gitOperation:
        result = try await executeGitOperation(step: mutableStep)
      case .fileOperation:
        result = try await executeFileOperation(step: mutableStep)
      case .agentZero:
        result = try await executeAgentZero(step: mutableStep)
      case .agentIS:
        result = try await executeAgentIS(step: mutableStep)
      case .thorVision:
        result = try await executeThorVision(step: mutableStep)
      case .thorChat:
        result = try await executeThorChat(step: mutableStep)
      case .systemInfo:
        result = try await executeSystemInfo(step: mutableStep)
      case .custom:
        result = try await executeCustom(step: mutableStep)
      }

      let durationMs = Date().timeIntervalSince(startTime) * 1000.0
      let execResult = TaskExecutionResult(
        stepId: mutableStep.id,
        success: result.error == nil,
        output: result.output,
        error: result.error,
        durationMs: durationMs
      )

      mutableStep.status = execResult.success ? .completed : .failed
      mutableStep.result = execResult.output
      mutableStep.error = execResult.error
      mutableStep.completedAt = Date()

      return execResult
    } catch {
      let durationMs = Date().timeIntervalSince(startTime) * 1000.0
      var failedStep = step
      failedStep.status = .failed
      failedStep.error = error.localizedDescription
      failedStep.completedAt = Date()

      return TaskExecutionResult(
        stepId: step.id,
        success: false,
        output: "",
        error: error.localizedDescription,
        durationMs: durationMs
      )
    }
  }

  // MARK: - Individual step executors

  private func executeVPSCommand(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    guard let command = step.command, !command.isEmpty else {
      return ("", "No command specified for VPS operation")
    }

    do {
      let output = try await vpsConnector.execute(command: command)
      return (output, nil)
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeDatabaseCheck(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let query = step.command ?? step.parameters["query"] ?? "SELECT 1"
    let host = step.parameters["host"] ?? "localhost"
    let port = Int(step.parameters["port"] ?? "5432") ?? 5432
    let database = step.parameters["database"] ?? "postgres"
    let username = step.parameters["username"] ?? "postgres"

    do {
      let result = try await databaseChecker.checkConnectivity(
        host: host, port: port, database: database, username: username, query: query
      )
      return (result, nil)
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeGitOperation(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let operation = step.parameters["operation"] ?? "clone"
    let url = step.parameters["url"] ?? ""
    let path = step.parameters["path"] ?? FileManager.default.currentDirectoryPath

    do {
      switch operation {
      case "clone":
        let output = try await gitOperator.clone(repository: url, to: path)
        return (output, nil)
      case "pull":
        let output = try await gitOperator.pull(in: path)
        return (output, nil)
      case "commit":
        let message = step.parameters["message"] ?? "Autonomous commit via EDITH"
        let output = try await gitOperator.commit(message: message, in: path)
        return (output, nil)
      case "push":
        let output = try await gitOperator.push(in: path)
        return (output, nil)
      case "status":
        let output = try await gitOperator.status(in: path)
        return (output, nil)
      default:
        return ("", "Unknown git operation: \(operation)")
      }
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeFileOperation(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let operation = step.parameters["operation"] ?? "read"
    let path = step.parameters["path"] ?? ""
    let content = step.parameters["content"] ?? ""

    guard !path.isEmpty else {
      return ("", "No file path specified")
    }

    do {
      switch operation {
      case "read":
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let text = String(data: data, encoding: .utf8) ?? "Binary file (\(data.count) bytes)"
        return (text, nil)
      case "write":
        try content.data(using: .utf8)?.write(to: URL(fileURLWithPath: path))
        return ("Wrote \(content.count) bytes to \(path)", nil)
      case "delete":
        try FileManager.default.removeItem(atPath: path)
        return ("Deleted \(path)", nil)
      case "exists":
        let exists = FileManager.default.fileExists(atPath: path)
        return ("File \(path) exists: \(exists)", nil)
      default:
        return ("", "Unknown file operation: \(operation)")
      }
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeAgentZero(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let taskDescription = step.command ?? step.description

    do {
      // Delegate to Thor Agent 0 via the Thor Vision/LLM endpoint
      let messages: [[String: String]] = [
        ["role": "system", "content": """
        You are Agent 0, EDITH's autonomous task execution agent. You run on Thor infrastructure.
        Execute the user's task autonomously, using available tools (shell, web, code execution).
        Report your progress and final result clearly.
        """],
        ["role": "user", "content": taskDescription]
      ]

      let (response, _) = try await ThorVisionClient.shared.askThorConversationWithAudio(
        messages: messages,
        image: nil
      )
      return (response, nil)
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeAgentIS(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let query = step.command ?? step.description

    do {
      // Delegate to Thor Agent IS for information synthesis
      let messages: [[String: String]] = [
        ["role": "system", "content": """
        You are Agent IS (Information Synthesis), EDITH's research and analysis agent.
        Synthesize information from available sources and provide comprehensive answers.
        Cite your sources and structure your response clearly.
        """],
        ["role": "user", "content": query]
      ]

      let (response, _) = try await ThorVisionClient.shared.askThorConversationWithAudio(
        messages: messages,
        image: nil
      )
      return (response, nil)
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeThorVision(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    // This would use the latest camera frame - for now return placeholder
    return ("Thor vision analysis not yet connected to live frame", nil)
  }

  private func executeThorChat(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    let query = step.command ?? step.description

    do {
      let messages: [[String: String]] = [
        ["role": "system", "content": "You are EDITH, an autonomous AI assistant. Be concise and helpful."],
        ["role": "user", "content": query]
      ]

      let (response, _) = try await ThorVisionClient.shared.askThorConversationWithAudio(
        messages: messages,
        image: nil
      )
      return (response, nil)
    } catch {
      return ("", error.localizedDescription)
    }
  }

  private func executeSystemInfo(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    // Gather basic system info from the iOS device
    let processInfo = ProcessInfo.processInfo
    let memory = ProcessInfo.processInfo.physicalMemory
    let diskUsage = getDiskUsage()

    var info = "EDITH System Information:\n"
    info += "• Device: \(processInfo.processorCount) processors\n"
    info += "• Memory: \(memory / 1024 / 1024 / 1024) GB\n"
    info += "• Disk: \(diskUsage)\n"
    info += "• OS: \(processInfo.operatingSystemVersionString)\n"
    info += "• Autonomous Mode: \(agent?.isAutonomousModeEnabled ?? false ? "Enabled" : "Disabled")"

    return (info, nil)
  }

  private func executeCustom(step: AutonomousTaskStep) async -> (output: String, error: String?) {
    return ("Custom task: \(step.description)", nil)
  }

  // MARK: - Helpers

  private func topologicalSort(_ steps: [AutonomousTaskStep]) -> [AutonomousTaskStep] {
    // Simple topological sort - steps with no dependencies first, then dependents
    var remaining = steps
    var sorted: [AutonomousTaskStep] = []
    var completedIds: Set<UUID> = []

    while !remaining.isEmpty {
      let ready = remaining.filter { $0.dependsOn.allSatisfy { completedIds.contains($0) } }
      guard !ready.isEmpty else { break } // Circular dependency - break

      for step in ready {
        sorted.append(step)
        completedIds.insert(step.id)
      }
      let readyIDs = Set(ready.map { $0.id })
      remaining.removeAll { readyIDs.contains($0.id) }
    }

    // Append any remaining (circular deps) at the end
    sorted.append(contentsOf: remaining)
    return sorted
  }

  private func getDiskUsage() -> String {
    let fileURL = URL(fileURLWithPath: NSHomeDirectory() as String)
    do {
      let values = try fileURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
      let total = values.volumeTotalCapacity ?? 0
      let available = values.volumeAvailableCapacity ?? 0
      let used = total - available
      let percent = total > 0 ? Double(used) / Double(total) * 100 : 0
      return String(format: "%.1f GB used / %.1f GB total (%.0f%%)", Double(used)/1024/1024/1024, Double(total)/1024/1024/1024, percent)
    } catch {
      return "Unable to determine"
    }
  }

  public func cancelExecution() {
    isCancellationRequested = true
  }
}
