//
// GitOperator.swift
// VisionClaw - Git operations via gateway
// Local process spawning is unavailable on iOS, so all git ops go through the gateway.
//
import Foundation

/// GitOperator performs git operations via the VisionClaw gateway.
@MainActor
public final class GitOperator: NSObject {
  private let session = URLSession(configuration: .default)

  public override init() {
    super.init()
  }

  /// Clone a repository via the gateway
  public func clone(repository url: String, to path: String) async throws -> String {
    return try await runGitOp(operation: "clone", parameters: [
      "url": url,
      "path": path
    ], timeout: 120.0)
  }

  /// Pull latest changes via the gateway
  public func pull(in path: String) async throws -> String {
    return try await runGitOp(operation: "pull", parameters: ["path": path], timeout: 60.0)
  }

  /// Commit changes via the gateway
  public func commit(message: String, in path: String) async throws -> String {
    return try await runGitOp(operation: "commit", parameters: [
      "path": path,
      "message": message
    ], timeout: 60.0)
  }

  /// Push to remote via the gateway
  public func push(in path: String) async throws -> String {
    return try await runGitOp(operation: "push", parameters: ["path": path], timeout: 60.0)
  }

  /// Get repository status via the gateway
  public func status(in path: String) async throws -> String {
    return try await runGitOp(operation: "status", parameters: ["path": path], timeout: 30.0)
  }

  private func runGitOp(operation: String, parameters: [String: String], timeout: TimeInterval) async throws -> String {
    guard let gatewayURL = URL(string: "\(Secrets.cloudGatewayURL)/v1/git/\(operation)") else {
      throw NSError(domain: "GitOperator", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid gateway URL"])
    }

    var payload: [String: Any] = parameters
    payload["timeout"] = Int(timeout)

    let jsonData = try JSONSerialization.data(withJSONObject: payload)

    var request = URLRequest(url: gatewayURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !Secrets.cloudGatewayToken.isEmpty {
      request.setValue("Bearer \(Secrets.cloudGatewayToken)", forHTTPHeaderField: "Authorization")
    }
    request.networkServiceType = .responsiveAV
    request.timeoutInterval = timeout + 5.0
    request.httpBody = jsonData

    let (data, response) = try await session.data(for: request)

    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
      throw NSError(domain: "GitOperator", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "Git proxy request failed with status \(statusCode)"])
    }

    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let output = json["stdout"] as? String else {
      throw NSError(domain: "GitOperator", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid git proxy response"])
    }

    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
