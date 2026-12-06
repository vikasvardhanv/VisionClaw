//
// VPSConnector.swift
// VisionClaw - SSH/VPS connectivity for autonomous command execution
// Connects via HTTP to the VisionClaw gateway which proxies SSH commands.
// Local process spawning is unavailable on iOS, so all commands go through the gateway.
//
import Foundation

public enum VPSAuthMethod {
  case password(String)
  case privateKey(String)
  case keychain(String)
}

/// VPSConnector executes commands on remote servers via the VisionClaw gateway.
/// The gateway (running on a server) handles the actual SSH connection.
@MainActor
public final class VPSConnector: NSObject {
  public let host: String
  public let port: Int
  public let username: String
  public let authMethod: VPSAuthMethod

  private let session = URLSession(configuration: .default)
  private var sessionCache: [String: String] = [:]

  public init(host: String, port: Int = 22, username: String, authMethod: VPSAuthMethod) {
    self.host = host
    self.port = port
    self.username = username
    self.authMethod = authMethod
    super.init()
  }

  /// Execute a command on the remote VPS via the gateway's SSH proxy.
  public func execute(command: String, timeout: TimeInterval = 30.0) async throws -> String {
    let cacheKey = "\(host):\(port)::\(command)"
    if let cached = sessionCache[cacheKey] {
      return cached
    }

    // Gateway SSH proxy endpoint
    guard let gatewayURL = URL(string: "\(Secrets.cloudGatewayURL)/v1/ssh/exec") else {
      throw NSError(domain: "VPSConnector", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid gateway URL"])
    }

    let payload: [String: Any] = [
      "host": host,
      "port": port,
      "username": username,
      "command": command,
      "auth_method": authMethodKey(),
      "timeout": Int(timeout)
    ]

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
      throw NSError(domain: "VPSConnector", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "SSH proxy request failed with status \(statusCode)"])
    }

    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let output = json["stdout"] as? String else {
      throw NSError(domain: "VPSConnector", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid SSH proxy response"])
    }

    sessionCache[cacheKey] = output
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func authMethodKey() -> String {
    switch authMethod {
    case .password: return "password"
    case .privateKey: return "private_key"
    case .keychain: return "keychain"
    }
  }

  public func checkConnectivity() async -> Bool {
    do {
      _ = try await execute(command: "echo OK", timeout: 5.0)
      return true
    } catch {
      return false
    }
  }

  public func clearCache() {
    sessionCache.removeAll()
  }
}
