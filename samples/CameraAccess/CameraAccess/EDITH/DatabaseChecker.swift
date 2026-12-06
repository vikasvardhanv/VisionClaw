//
// DatabaseChecker.swift
// VisionClaw - Database connectivity checking via gateway
// Local process spawning is unavailable on iOS, so all DB checks go through the gateway.
//
import Foundation

/// DatabaseChecker tests database connectivity via the VisionClaw gateway.
@MainActor
public final class DatabaseChecker: NSObject {
  private let session = URLSession(configuration: .default)

  public override init() {
    super.init()
  }

  /// Check connectivity to a database via the gateway proxy.
  public func checkConnectivity(
    host: String,
    port: Int,
    database: String,
    username: String,
    password: String? = nil,
    query: String = "SELECT 1"
  ) async throws -> String {
    let startTime = Date()

    guard let gatewayURL = URL(string: "\(Secrets.cloudGatewayURL)/v1/db/check") else {
      throw NSError(domain: "DatabaseChecker", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid gateway URL"])
    }

    let payload: [String: Any] = [
      "host": host,
      "port": port,
      "database": database,
      "username": username,
      "password": password ?? "",
      "query": query
    ]

    let jsonData = try JSONSerialization.data(withJSONObject: payload)

    var request = URLRequest(url: gatewayURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !Secrets.cloudGatewayToken.isEmpty {
      request.setValue("Bearer \(Secrets.cloudGatewayToken)", forHTTPHeaderField: "Authorization")
    }
    request.networkServiceType = .responsiveAV
    request.timeoutInterval = 30.0
    request.httpBody = jsonData

    let (data, response) = try await session.data(for: request)

    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
      throw NSError(domain: "DatabaseChecker", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "DB check request failed with status \(statusCode)"])
    }

    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let result = json["result"] as? String else {
      throw NSError(domain: "DatabaseChecker", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid DB check response"])
    }

    let latencyMs = Date().timeIntervalSince(startTime) * 1000.0
    return "\(result) (gateway latency: \(Int(latencyMs))ms)"
  }
}
