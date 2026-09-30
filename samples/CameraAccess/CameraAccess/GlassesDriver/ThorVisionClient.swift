import Foundation
import UIKit
import Network

public struct ThorDetection: Identifiable, Codable {
  public var id: String { "\(label)_\(trackId ?? 0)_\(confidence)" }
  public let label: String
  public let confidence: Double
  public let bbox: [Double] // [x_min, y_min, x_max, y_max]
  public let inCenterFocus: Bool?
  public let trackId: Int?

  enum CodingKeys: String, CodingKey {
    case label
    case className = "class_name"
    case confidence
    case bbox
    case inCenterFocus = "in_center_focus"
    case trackId = "track_id"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let l = try? container.decode(String.self, forKey: .label) {
      self.label = l
    } else if let c = try? container.decode(String.self, forKey: .className) {
      self.label = c
    } else {
      self.label = "object"
    }
    self.confidence = (try? container.decode(Double.self, forKey: .confidence)) ?? 0.0
    self.bbox = (try? container.decode([Double].self, forKey: .bbox)) ?? []
    self.inCenterFocus = try? container.decode(Bool.self, forKey: .inCenterFocus)
    self.trackId = try? container.decode(Int.self, forKey: .trackId)
  }

  public init(label: String, confidence: Double, bbox: [Double], inCenterFocus: Bool? = nil, trackId: Int? = nil) {
    self.label = label
    self.confidence = confidence
    self.bbox = bbox
    self.inCenterFocus = inCenterFocus
    self.trackId = trackId
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(label, forKey: .label)
    try container.encode(confidence, forKey: .confidence)
    try container.encode(bbox, forKey: .bbox)
    try container.encodeIfPresent(inCenterFocus, forKey: .inCenterFocus)
    try container.encodeIfPresent(trackId, forKey: .trackId)
  }
}

public struct ThorVaultItem: Codable {
  public let sceneSummary: String?

  enum CodingKeys: String, CodingKey {
    case sceneSummary = "scene_summary"
  }
}

/// One edge of the scene graph: two things and how they relate.
public struct ThorRelation: Codable {
  public let subjectLabel: String
  public let objectLabel: String
  public let predicate: String
  public let subject: Int
  public let object: Int

  enum CodingKeys: String, CodingKey {
    case subjectLabel = "subject_label"
    case objectLabel = "object_label"
    case predicate
    case subject
    case object
  }

  /// "person holding cup"
  public var phrase: String { "\(subjectLabel) \(predicate) \(objectLabel)" }
}

public struct ThorAnalysisResponse: Codable {
  public let detections: [ThorDetection]?
  public let relations: [ThorRelation]?
  public let annotatedImageBase64: String?
  public let processingTimeMs: Double?
  public let latencyMs: Double?
  public let frameWidth: Double?
  public let frameHeight: Double?
  public let vaultItem: ThorVaultItem?

  enum CodingKeys: String, CodingKey {
    case detections
    case relations
    case annotatedImageBase64 = "annotated_image_base64"
    case processingTimeMs = "processing_time_ms"
    case latencyMs = "latency_ms"
    case frameWidth = "frame_width"
    case frameHeight = "frame_height"
    case vaultItem = "vault_item"
  }
}

public struct ThorAnalysisResult {
  public let detections: [ThorDetection]
  public let relations: [ThorRelation]
  public let annotatedImage: UIImage?
  public let rawImage: UIImage
  public let summaryText: String
  public let frameWidth: Double
  public let frameHeight: Double
}

@MainActor
public class ThorVisionClient: ObservableObject {
  public static let shared = ThorVisionClient()

  @Published public var isAnalyzing: Bool = false
  @Published public var lastResult: ThorAnalysisResult?
  @Published public var lastError: String?

  // On-Demand Vision Detection (OFF by default — only enabled when user explicitly requests)
  @Published public var isLiveDetectionActive: Bool = false
  @Published public var liveDetections: [ThorDetection] = []
  @Published public var liveAnnotatedImage: UIImage?
  @Published public var liveSummary: String = ""
  @Published public var lastLatencyMs: Double = 0
  @Published public var targetPrompt: String = ""
  @Published public var frameWidth: Double = 960
  @Published public var frameHeight: Double = 1440
  @Published public var activeModel: String = "yolo-ambient"
  @Published public var availableServerModels: [String] = []
  private var isProcessingFrame: Bool = false
  private var lastProcessTime: Date = .distantPast

  private let session: URLSession

  private init() {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 20
    config.httpShouldUsePipelining = true
    config.httpMaximumConnectionsPerHost = 4
    // Completely bypass all system proxies and iCloud Private Relay MASQUE proxy
    config.connectionProxyDictionary = [:]
    config.waitsForConnectivity = false
    self.session = URLSession(configuration: config)
    triggerLocalNetworkPrivacyPrompt()
    Task {
      await self.fetchServerHealth()
    }
  }

  /// Proactively requests local network access from iOS
  public func triggerLocalNetworkPrivacyPrompt() {
    let parameters = NWParameters()
    parameters.includePeerToPeer = true
    let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: parameters)
    browser.stateUpdateHandler = { _ in }
    browser.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      browser.cancel()
    }
  }

  /// Queries the Thor Vision server health endpoint to discover active GPU models
  public func fetchServerHealth() async {
    guard let url = URL(string: "\(baseURL)/health") else { return }
    var req = URLRequest(url: url)
    req.networkServiceType = .responsiveAV
    req.timeoutInterval = 3.0
    if let (data, resp) = try? await session.data(for: req),
       let http = resp as? HTTPURLResponse, http.statusCode == 200,
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let models = json["models"] as? [String] {
        await MainActor.run {
          self.availableServerModels = models
        }
      }
    }
  }

  /// Scales an image to a maximum dimension of 640px to optimize YOLOv8 GPU inference latency & reduce payload by 90%+
  public func downsampledForInference(_ image: UIImage, maxDimension: CGFloat = 640) -> UIImage {
    let size = image.size
    guard size.width > maxDimension || size.height > maxDimension else { return image }
    let scale = maxDimension / max(size.width, size.height)
    let newSize = CGSize(width: size.width * scale, height: size.height * scale)

    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
    return renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: newSize))
    }
  }

  /// Continuous scan stream. Always YOLO — grounding is far too slow to run
  /// per frame, so a target prompt never reaches this path. One-shot grounding
  /// goes through `locate(image:prompt:)` instead.
  public func processLiveFrame(image: UIImage, targetPrompt: String? = nil) {
    guard isLiveDetectionActive, !isProcessingFrame else { return }
    let now = Date()
    // YOLO runs ~14ms on Thor, so hold 12 FPS.
    guard now.timeIntervalSince(lastProcessTime) >= 0.08 else { return }
    lastProcessTime = now
    isProcessingFrame = true

    Task {
      do {
        let result = try await self.analyze(image: image, returnAnnotated: true, targetPrompt: nil)
        await MainActor.run {
          self.liveDetections = result.detections
          self.liveAnnotatedImage = result.annotatedImage
          self.liveSummary = result.summaryText
          self.lastError = nil
          self.isProcessingFrame = false
        }
      } catch {
        await MainActor.run {
          self.lastError = error.localizedDescription
          self.isProcessingFrame = false
        }
      }
    }
  }

  public var baseURL: String {
    let custom = SettingsManager.shared.thorVisionHost.trimmingCharacters(in: .whitespacesAndNewlines)
    return custom.isEmpty ? Secrets.thorVisionHost : custom
  }

  /// Sends a camera frame to Thor YOLOv8 + Supervision (or LocateAnything) for object detection & annotation
  public func analyze(image: UIImage, returnAnnotated: Bool = true, targetPrompt: String? = nil, wantsRelations: Bool = false) async throws -> ThorAnalysisResult {
    let inferenceImage = downsampledForInference(image, maxDimension: 640)
    guard let jpegData = inferenceImage.jpegData(compressionQuality: 0.5) else {
      throw NSError(domain: "ThorVision", code: 400, userInfo: [NSLocalizedDescriptionKey: "Failed to encode JPEG"])
    }

    isAnalyzing = true
    lastError = nil
    defer { isAnalyzing = false }

    let base64String = jpegData.base64EncodedString()
    let primaryHost = baseURL

    do {
      return try await performAnalyze(host: primaryHost, base64String: base64String, returnAnnotated: returnAnnotated, rawImage: image, targetPrompt: targetPrompt, wantsRelations: wantsRelations)
    } catch {
      // Off the home network the .local name will not resolve, so fall back to
      // Tailscale. Keyed on the Tailscale host itself rather than on whatever
      // the LAN address happens to be today, which drifts with DHCP.
      let fallbackHost = (primaryHost == Secrets.thorVisionTailscaleHost)
        ? Secrets.thorVisionHost
        : Secrets.thorVisionTailscaleHost
      if fallbackHost != primaryHost {
        NSLog("[ThorVision] Primary host %@ error (%@), trying fallback host: %@", primaryHost, error.localizedDescription, fallbackHost)
        return try await performAnalyze(host: fallbackHost, base64String: base64String, returnAnnotated: returnAnnotated, rawImage: image, targetPrompt: targetPrompt, wantsRelations: wantsRelations)
      }
      throw error
    }
  }

  private func performAnalyze(host: String, base64String: String, returnAnnotated: Bool, rawImage: UIImage, targetPrompt: String?, wantsRelations: Bool = false) async throws -> ThorAnalysisResult {
    guard let url = URL(string: "\(host)/v1/vision/analyze") else {
      throw NSError(domain: "ThorVision", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid Thor URL: \(host)"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.networkServiceType = .responsiveAV

    // A prompt means the user explicitly asked to find something, which is the
    // only case that reaches LocateAnything. The scan stream passes none, so it
    // always stays on YOLO.
    let prompt = targetPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let isGrounding = !prompt.isEmpty && !wantsRelations

    var payload: [String: Any] = [
      "image_base64": base64String,
      "focus_zone_scale": 0.5,
      "return_annotated": returnAnnotated,
      "return_crops": false,
      "model": isGrounding ? "locate-anything-3b" : "yolo-ambient",
      "route": wantsRelations ? "relate-graph" : (isGrounding ? "locate-grounding" : "fast-ambient")
    ]

    if wantsRelations {
      // SAM segments the whole frame before the relation model runs; measured
      // ~29s warm and ~47s cold on Thor.
      request.timeoutInterval = 120
    }

    if isGrounding {
      payload["prompt"] = prompt
      // Grounding runs for seconds; the ambient default would abort it.
      request.timeoutInterval = 45
    }

    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      let nsErr = error as NSError
      if nsErr.code == -1009 || nsErr.localizedDescription.contains("offline") {
        if host.contains("192.168.") || host.contains("10.") || host.contains("172.") {
          throw NSError(domain: "ThorVision", code: -1009, userInfo: [
            NSLocalizedDescriptionKey: "Local Network access prohibited. In iPhone Settings > EDITH, toggle 'Local Network' ON."
          ])
        }
      }
      throw error
    }

    guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
      let errText = String(data: data, encoding: .utf8) ?? "HTTP Error"
      throw NSError(domain: "ThorVision", code: (response as? HTTPURLResponse)?.statusCode ?? 500,
                    userInfo: [NSLocalizedDescriptionKey: "Thor error (\((response as? HTTPURLResponse)?.statusCode ?? 500)): \(errText)"])
    }

    let decoded = try JSONDecoder().decode(ThorAnalysisResponse.self, from: data)
    let detections = decoded.detections ?? []

    var annotatedImg: UIImage? = nil
    if let b64 = decoded.annotatedImageBase64, let imgData = Data(base64Encoded: b64) {
      annotatedImg = UIImage(data: imgData)
    }

    if let w = decoded.frameWidth, let h = decoded.frameHeight, w > 0, h > 0 {
      self.frameWidth = w
      self.frameHeight = h
    } else {
      self.frameWidth = Double(rawImage.size.width)
      self.frameHeight = Double(rawImage.size.height)
    }

    let relations = decoded.relations ?? []

    let summary: String
    if let s = decoded.vaultItem?.sceneSummary, !s.isEmpty {
      summary = s
    } else if !relations.isEmpty {
      summary = relations.prefix(3).map(\.phrase).joined(separator: "; ")
    } else if detections.isEmpty {
      summary = "No objects detected in frame"
    } else {
      let labels = detections.map { "\($0.label) (\(Int($0.confidence * 100))%)" }
      summary = "Detected: " + labels.joined(separator: ", ")
    }

    let result = ThorAnalysisResult(
      detections: detections,
      relations: relations,
      annotatedImage: annotatedImg,
      rawImage: rawImage,
      summaryText: summary,
      frameWidth: self.frameWidth,
      frameHeight: self.frameHeight
    )

    self.lastResult = result
    self.lastLatencyMs = decoded.latencyMs ?? decoded.processingTimeMs ?? 0
    return result
  }

  /// Sends a structured multi-turn conversation with memory to Thor with optional camera frame
  public func askThorConversation(messages: [[String: Any]], image: UIImage? = nil) async throws -> String {
    let primaryHost = baseURL
    var formattedMessages: [[String: Any]] = []

    for (index, msg) in messages.enumerated() {
      let role = msg["role"] as? String ?? "user"
      let content = msg["content"] as? String ?? ""

      // If image is attached, embed it in the latest user message
      if index == messages.count - 1 && role == "user", let img = image {
        let inferenceImage = downsampledForInference(img, maxDimension: 640)
        if let jpegData = inferenceImage.jpegData(compressionQuality: 0.5) {
          let base64String = jpegData.base64EncodedString()
          formattedMessages.append([
            "role": role,
            "content": [
              ["type": "text", "text": content.isEmpty ? "Describe what you see in front of me." : content],
              ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64String)"]]
            ]
          ])
          continue
        }
      }

      formattedMessages.append([
        "role": role,
        "content": content
      ])
    }

    let payload: [String: Any] = [
      "model": "vision-supervision",
      "messages": formattedMessages,
      "max_tokens": 140,
      "temperature": 0.2,
      "return_audio": true
    ]

    return try await performThorChat(host: primaryHost, payload: payload)
  }

  /// Multimodal completion with Thor YOLO + Supervision + LLM returning both text and direct audio
  public func askThorConversationWithAudio(
    messages: [[String: String]],
    image: UIImage? = nil
  ) async throws -> (text: String, audio: Data?) {
    let primaryHost = baseURL
    var formattedMessages: [[String: Any]] = []

    // Ensure EDITH system identity is always enforced
    formattedMessages.append([
      "role": "system",
      "content": "You are E.D.I.T.H. (Even Dead, I'm The Hero), an advanced tactical AI assistant integrated into smart glasses. You address the user with crisp, concise, intelligent situational awareness. Always identify yourself as EDITH, never as JARVIS. If vision telemetry or camera imagery is provided, give full, precise details about what you see. You have access to the following systems: Thor GPU (NVIDIA Locate Anything, YOLOv11, Qwen3-VL), Agent Zero autonomous agent (web browsing, code execution, file operations, server tasks), Project Nexus VPS (full server control), Media Vault (photo and video archive from the smart glasses), Thor Voice (Qwen3-TTS, Piper), and all connected services. When the user asks you to DO something, confirm you are delegating it to Agent Zero for execution."
    ])

    for (index, msg) in messages.enumerated() {
      let role = msg["role"] ?? "user"
      let content = msg["content"] ?? ""

      // If image is attached, embed it in the latest user message
      if index == messages.count - 1 && role == "user", let img = image {
        let inferenceImage = downsampledForInference(img, maxDimension: 640)
        if let jpegData = inferenceImage.jpegData(compressionQuality: 0.5) {
          let base64String = jpegData.base64EncodedString()
          var textContent = content.isEmpty ? "Describe what you see in front of me." : content
          if !liveSummary.isEmpty && !liveSummary.contains("No objects") {
            textContent += "\n[Real-time Vision Telemetry: \(liveSummary)]"
          }
          formattedMessages.append([
            "role": role,
            "content": [
              ["type": "text", "text": textContent],
              ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64String)"]]
            ]
          ])
          continue
        }
      }

      formattedMessages.append([
        "role": role,
        "content": content
      ])
    }

    let payload: [String: Any] = [
      "model": "vision-supervision",
      "messages": formattedMessages,
      "max_tokens": 140,
      "temperature": 0.2,
      "return_audio": true
    ]

    do {
      return try await performThorChatWithAudio(host: primaryHost, payload: payload)
    } catch {
      // Off the home network the .local name will not resolve, so fall back to
      // Tailscale. Keyed on the Tailscale host itself rather than on whatever
      // the LAN address happens to be today, which drifts with DHCP.
      let fallbackHost = (primaryHost == Secrets.thorVisionTailscaleHost)
        ? Secrets.thorVisionHost
        : Secrets.thorVisionTailscaleHost
      if fallbackHost != primaryHost {
        NSLog("[ThorVision] Primary host %@ chat error (%@), trying fallback host: %@", primaryHost, error.localizedDescription, fallbackHost)
        return try await performThorChatWithAudio(host: fallbackHost, payload: payload)
      }
      throw error
    }
  }

  /// Multimodal completion with Thor YOLO + Supervision + LLM
  public func askThor(image: UIImage, prompt: String) async throws -> String {
    let msgs: [[String: Any]] = [["role": "user", "content": prompt]]
    return try await askThorConversation(messages: msgs, image: image)
  }

  /// Conversational text completion with Thor (for non-visual conversational queries)
  public func askThorText(prompt: String) async throws -> String {
    let msgs: [[String: Any]] = [["role": "user", "content": prompt]]
    return try await askThorConversation(messages: msgs, image: nil)
  }

  private func performThorChat(host: String, payload: [String: Any]) async throws -> String {
    let result = try await performThorChatWithAudio(host: host, payload: payload)
    return result.text
  }

  private func performThorChatWithAudio(host: String, payload: [String: Any]) async throws -> (text: String, audio: Data?) {
    guard let url = URL(string: "\(host)/v1/chat/completions") else {
      throw NSError(domain: "ThorVision", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid Thor URL: \(host)"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.networkServiceType = .responsiveAV
    request.timeoutInterval = 18.0
    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let (data, response) = try await session.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
      let errText = String(data: data, encoding: .utf8) ?? "Unknown HTTP error"
      throw NSError(domain: "ThorVision", code: (response as? HTTPURLResponse)?.statusCode ?? 500,
                    userInfo: [NSLocalizedDescriptionKey: "Thor Chat error: \(errText)"])
    }

    if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
       let choices = json["choices"] as? [[String: Any]],
       let firstChoice = choices.first,
       let message = firstChoice["message"] as? [String: Any],
       let content = message["content"] as? String {
      let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
      var audioData: Data? = nil
      if let audioB64 = json["audio_base64"] as? String, !audioB64.isEmpty {
        audioData = Data(base64Encoded: audioB64)
      }
      return (text, audioData)
    }

    return ("At your service, sir.", nil)
  }

  /// Synthesizes speech using Thor Voice Server (Piper on 8189 or Qwen3-TTS on 8200)
  public func fetchThorVoiceAudio(text: String) async throws -> Data {
    let cleanText = text.replacingOccurrences(of: "\n", with: " ")
    let formBody = "text=" + (cleanText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanText)
    guard let bodyData = formBody.data(using: .utf8) else {
      throw NSError(domain: "ThorVoice", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid text encoding"])
    }

    // 1. Try fast Piper voice on 8189 (sub-second synthesis)
    if let piperUrl = URL(string: "\(Secrets.thorPiperVoiceHost)/tts") {
      var piperReq = URLRequest(url: piperUrl)
      piperReq.httpMethod = "POST"
      piperReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      piperReq.networkServiceType = .responsiveAV
      // Piper answers in ~1.3s over Tailscale; a 2s budget aborted valid responses.
      piperReq.timeoutInterval = 6.0
      piperReq.httpBody = bodyData
      if let (pData, pResp) = try? await session.data(for: piperReq),
         let pHttp = pResp as? HTTPURLResponse, pHttp.statusCode == 200, pData.count > 100 {
        return pData
      }
    }

    // 2. Try Qwen3-TTS on 8200
    if let qwenUrl = URL(string: "\(Secrets.thorVoiceHost)/tts") {
      var qwenReq = URLRequest(url: qwenUrl)
      qwenReq.httpMethod = "POST"
      qwenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      qwenReq.networkServiceType = .responsiveAV
      // Qwen3-TTS measures ~2.7s over Tailscale.
      qwenReq.timeoutInterval = 10.0
      qwenReq.httpBody = bodyData
      if let (qData, qResp) = try? await session.data(for: qwenReq),
         let qHttp = qResp as? HTTPURLResponse, qHttp.statusCode == 200, qData.count > 100 {
        return qData
      }
    }

    throw NSError(domain: "ThorVoice", code: 500, userInfo: [NSLocalizedDescriptionKey: "TTS audio synthesis failed"])
  }
}
