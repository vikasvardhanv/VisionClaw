import Foundation

enum ClaudeConfig {

  // User-configurable values (Settings screen overrides, falling back to Secrets.swift)
  static var apiKey: String { SettingsManager.shared.claudeAPIKey }
  static var baseURL: String { SettingsManager.shared.claudeGatewayURL }
  static var model: String { SettingsManager.shared.claudeModel }
  static var systemPrompt: String { SettingsManager.shared.claudeSystemPrompt }

  static var isConfigured: Bool {
    return apiKey != "YOUR_CLAUDE_API_KEY" && !apiKey.isEmpty
  }

  /// Base URL of the Claude gateway, scheme included (e.g. "http://Mac.local:18790" or "https://gw.example.com").
  static var gatewayBaseURL: String {
    baseURL.hasPrefix("http") ? baseURL : "http://\(baseURL)"
  }

  /// Full chat endpoint.
  static var chatEndpoint: String {
    "\(gatewayBaseURL)/claude"
  }
}
