import Foundation
import SwiftUI

/// HTTP bridge to the VisionClaw Claude gateway (`/claude`).
/// Sends text + optional base64 JPEG frames, receives Claude's text response.
/// Unlike the Gemini/OpenClaw path there is no WebSocket and no separate tool
/// router: Claude handles tool calling natively through the gateway's MCP layer.
@MainActor
final class ClaudeBridge: ObservableObject {
  static let shared = ClaudeBridge()

  private let session = URLSession.shared

  /// Last response text from Claude, surfaced to the UI.
  @Published private(set) var lastResponse: String = ""
  /// Whether a request is in flight.
  @Published private(set) var isStreaming = false
  /// Any error from the last request.
  @Published private(set) var lastError: String?

  /// Send a message to Claude and return the response text.
  /// - Parameters:
  ///   - text: The user's spoken transcription.
  ///   - images: Base64-encoded JPEG camera frames (most recent first).
  ///   - conversationId: Optional conversation id for history continuity.
  func send(
    text: String,
    images: [String] = [],
    conversationId: String? = nil
  ) async -> String {
    guard ClaudeConfig.isConfigured else {
      let message = "Claude gateway address not set. Add it in Settings."
      lastError = message
      return message
    }

    isStreaming = true
    lastError = nil
    defer { isStreaming = false }

    var body: [String: Any] = ["text": text]
    if !images.isEmpty { body["images"] = images }
    if let conversationId { body["conversation_id"] = conversationId }

    guard let url = URL(string: ClaudeConfig.chatEndpoint) else {
      lastError = "Invalid Claude gateway URL."
      return lastError ?? "Invalid URL"
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 60
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !ClaudeConfig.apiKey.isEmpty, ClaudeConfig.apiKey != "YOUR_CLAUDE_API_KEY" {
      request.setValue("Bearer \(ClaudeConfig.apiKey)", forHTTPHeaderField: "Authorization")
    }

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    } catch {
      lastError = "Failed to encode request."
      return lastError ?? "Encoding error"
    }

    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        lastError = "Invalid response from Claude gateway."
        return lastError ?? "Invalid response"
      }

      if http.statusCode == 401 {
        lastError = "Claude gateway token rejected. Check Settings."
        return lastError ?? "Unauthorized"
      }
      if http.statusCode != 200 {
        lastError = "Claude gateway returned status \(http.statusCode)."
        return lastError ?? "Server error"
      }

      guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = (json["text"] as? String) ?? (json["content"] as? String) else {
        lastError = "Could not parse Claude response."
        return lastError ?? "Parse error"
      }

      lastResponse = content
      return content
    } catch {
      lastError = error.localizedDescription
      return lastError ?? "Request failed"
    }
  }
}
