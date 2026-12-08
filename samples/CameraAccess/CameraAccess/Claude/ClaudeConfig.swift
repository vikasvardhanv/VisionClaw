import Foundation

enum ClaudeConfig {

  // User-configurable values (Settings screen overrides, falling back to Secrets.swift)
  static var apiKey: String {
    let key = SettingsManager.shared.claudeAPIKey
    if !key.isEmpty, key != "YOUR_CLAUDE_API_KEY" { return key }
    // Send the sign-in token only to the cloud gateway, and only over HTTPS.
    let target = URL(string: gatewayBaseURL)
    guard target?.scheme == "https",
          target?.host == URL(string: SettingsManager.shared.cloudGatewayURL)?.host
    else { return "" }
    return SettingsManager.shared.cloudGatewayToken
  }
  static var baseURL: String { SettingsManager.shared.claudeGatewayURL }
  static var model: String { SettingsManager.shared.claudeModel }
  static var systemPrompt: String { SettingsManager.shared.claudeSystemPrompt }

  static var isConfigured: Bool {
    // The gateway holds the Anthropic key. The app only needs the gateway address.
    return !baseURL.isEmpty && !baseURL.contains("YOUR_MAC_HOSTNAME")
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
