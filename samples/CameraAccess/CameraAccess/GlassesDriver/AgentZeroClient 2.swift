import Foundation

@MainActor
public class AgentZeroClient {
  public static let shared = AgentZeroClient()

  private let session = URLSession.shared

  public func dispatch(task: String, visionContext: String?, conversationHistory: [[String: String]]) async -> String {
    guard let url = URL(string: "\(Secrets.thorVisionHost)/v1/chat/completions") else {
      return "Agent Zero connection error."
    }

    let systemPrompt = """
    You are CEO (Agent Zero), an autonomous executive agent with access to tools.
    Available tools: Coolify cloud deployment, Thor GPU, repo tests, shell execution.
    Current vision context: \(visionContext ?? "None available")
    """

    var messages = conversationHistory
    // Replace last message with system context
    if !messages.isEmpty && messages.last?["role"] == "user" {
      let lastContent = messages.last?["content"] ?? ""
      messages[messages.count - 1]["content"] = "\(lastContent)\n\nVision: \(visionContext ?? "none")"
    }

    let payload: [String: Any] = [
      "model": "qwen3-coder:latest",
      "messages": [
        ["role": "system", "content": systemPrompt]
      ] + messages,
      "max_tokens": 512,
      "temperature": 0.3,
      "return_audio": false
    ]

    do {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.timeoutInterval = 60
      request.httpBody = try JSONSerialization.data(withJSONObject: payload)

      let (data, response) = try await session.data(for: request)

      guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
        return "Agent Zero request failed."
      }

      if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
         let choices = json["choices"] as? [[String: Any]],
         let message = choices.first?["message"] as? [String: Any],
         let content = message["content"] as? String {
        return content
      }

      return "Agent Zero processed your request."
    } catch {
      return "Agent Zero error: \(error.localizedDescription)"
    }
  }
}
