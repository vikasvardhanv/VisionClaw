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
  private let pathMonitor = NWPathMonitor()
  private let monitorQueue = DispatchQueue(label: "ThorVision.PathMonitor")
  @Published public var isCellular: Bool = false
  @Published public var isWifi: Bool = false
  @Published public var isConnectedToNetwork: Bool = true
  private var activeVerifiedHost: String? = nil
  private var lastProbedTime: Date = .distantPast

  private init() {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 20
    config.httpShouldUsePipelining = true
    config.httpMaximumConnectionsPerHost = 4
    // Completely bypass all system proxies and iCloud Private Relay MASQUE proxy
    config.connectionProxyDictionary = [:]
    config.waitsForConnectivity = false
    self.session = URLSession(configuration: config)

    setupNetworkMonitoring()
    triggerLocalNetworkPrivacyPrompt()
    Task {
      await self.probeFastestHost()
      await self.fetchServerHealth()
    }
  }

  private func setupNetworkMonitoring() {
    pathMonitor.pathUpdateHandler = { [weak self] path in
      let isWifiNow = path.usesInterfaceType(.wifi)
      let isCellularNow = path.usesInterfaceType(.cellular)
      let isConnected = path.status == .satisfied

      Task { @MainActor [weak self] in
        guard let self = self else { return }
        let wasWifi = self.isWifi
        self.isWifi = isWifiNow
        self.isCellular = isCellularNow
        self.isConnectedToNetwork = isConnected

        // If interface changed or disconnected, re-probe reachable hosts immediately
        if wasWifi != isWifiNow || !isConnected {
          NSLog("[ThorVision] Network changed (WiFi: %d -> %d, Cellular: %d). Invalidating active host.", wasWifi, isWifiNow, isCellularNow)
          self.activeVerifiedHost = nil
          await self.probeFastestHost()
        }
      }
    }
    pathMonitor.start(queue: monitorQueue)
  }

    /// Concurrently probes candidate hosts with a lightweight /health ping to instantly discover the fastest reachable host
    public func probeFastestHost() async {
      let now = Date()
      guard now.timeIntervalSince(lastProbedTime) >= 2.0 else { return }
      lastProbedTime = now

      let hosts = self.candidateHosts
      let session = self.session
      await withTaskGroup(of: String?.self) { group in
        for host in hosts {
          group.addTask {
            guard let url = URL(string: "\(host)/health") else { return nil }
            var req = URLRequest(url: url)
            // Longer timeout for public HTTPS (TLS handshake), shorter for LAN
            req.timeoutInterval = host.contains("192.168.") || host.contains("10.") || host.contains("172.") ? 1.5 : 4.0
            req.networkServiceType = .responsiveAV
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
              return host
            }
            return nil
          }
        }

        for await winner in group {
          if let reachable = winner {
            if self.activeVerifiedHost != reachable {
              NSLog("[ThorVision] Fast probe selected reachable host: %@", reachable)
              self.activeVerifiedHost = reachable
            }
            break
          }
        }
      }
      if let host = activeVerifiedHost, host != warmedHost {
        warmedHost = host
        Task.detached { [session] in await Self.warmModels(host: host, session: session) }
      }
    }

  private var warmedHost: String?

  /// Thor loads YOLO (~3s) and LocateAnything (~28s) on first use. Fire one tiny request at each so the first real camera frame is fast.
  private static func warmModels(host: String, session: URLSession) async {
    // 64x64 JPEG
    let tiny = "/9j/4AAQSkZJRgABAQAASABIAAD/4QCARXhpZgAATU0AKgAAAAgABAEaAAUAAAABAAAAPgEbAAUAAAABAAAARgEoAAMAAAABAAIAAIdpAAQAAAABAAAATgAAAAAAAABIAAAAAQAAAEgAAAABAAOgAQADAAAAAQABAACgAgAEAAAAAQAAAECgAwAEAAAAAQAAAEAAAAAA/+0AOFBob3Rvc2hvcCAzLjAAOEJJTQQEAAAAAAAAOEJJTQQlAAAAAAAQ1B2M2Y8AsgTpgAmY7PhCfv/AABEIAEAAQAMBIgACEQEDEQH/xAAfAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0BAgMABBEFEiExQQYTUWEHInEUMoGRoQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4eLj5OXm5+jp6vHy8/T19vf4+fr/xAAfAQADAQEBAQEBAQEBAAAAAAAAAQIDBAUGBwgJCgv/xAC1EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/2wBDAA8PDw8PDxoPDxokGhoaJDEkJCQkMT4xMTExMT5LPj4+Pj4+S0tLS0tLS0taWlpaWlppaWlpaXZ2dnZ2dnZ2dnb/2wBDARITEx4cHjQcHDR7VEVUe3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3v/3QAEAAT/2gAMAwEAAhEDEQA/APQ6KKKACiiigAooooAKKKKAP//Q9DrB1S+ERmh3YPlnAHXcen881uO2xC57AmvN43YXzy3mW8xtw9wTg4+mCKzqSstDejFN3Z6BYSSTWcUkowxQZz61aqt5hMauD94E04S4xkHliO3FWjGW5PRUAmwoJU85z7UgZpjlSVGOn1piLFFV/O2Ku4Zyuc1Mjb1DDvQB/9H0JlDqVPQjFcjrWnrE1pKjYCHY3HXvXX1R1Cy+3QrFu2lXDA/Tr+lTJXWhpTlZq+xYMXyIi9Fx+VRhZWxuQD589c496tUVRmVNkzD5lAznPPvkU8LKjEqM59/Tp+dWKKAKRhkfaWUAhcev4VaiUrGqt1Ap9FAH/9L0OiiigAooooAKKKKACiiigD//2Q=="
    for (model, route, prompt) in [("yolo-ambient", "fast-ambient", nil), ("locate-anything-3b", "locate-grounding", "person")] as [(String, String, String?)] {
      guard let url = URL(string: "\(host)/v1/vision/analyze") else { continue }
      var req = URLRequest(url: url)
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.timeoutInterval = 60
      var body: [String: Any] = ["image_base64": tiny, "model": model, "route": route, "conf_threshold": 0.25, "return_annotated": false, "return_crops": false, "focus_zone_scale": 0.5]
      if let prompt { body["prompt"] = prompt }
      req.httpBody = try? JSONSerialization.data(withJSONObject: body)
      _ = try? await session.data(for: req)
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

  public var candidateHosts: [String] {
    var list: [String] = []

    // 1. If we have a verified working host for the current network, put it FIRST
    if let verified = activeVerifiedHost, !verified.isEmpty {
      list.append(verified)
    }

    let custom = SettingsManager.shared.thorVisionHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if !custom.isEmpty && !Secrets.staleThorHosts.contains(where: custom.contains) && !list.contains(custom) {
      list.append(custom)
    }

    // Thor direct HTTP only. The vision domain is not used: its origin does not answer.
    // Tailscale works on cellular and Wi-Fi. LAN is added on Wi-Fi only (192.168 is unroutable on cellular).
    if !list.contains(Secrets.thorVisionTailscaleHost) {
      list.append(Secrets.thorVisionTailscaleHost)
    }
    if !isCellular && !list.contains(Secrets.thorVisionHost) {
      list.append(Secrets.thorVisionHost)
    }

    return list
  }

  public var baseURL: String {
    if let verified = activeVerifiedHost, !verified.isEmpty {
      return verified
    }
    let custom = SettingsManager.shared.thorVisionHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if !custom.isEmpty && !Secrets.staleThorHosts.contains(where: custom.contains) {
      return custom
    }
    return Secrets.thorVisionTailscaleHost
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
    let hosts = candidateHosts
    var lastThrownError: Error?

    for host in hosts {
      do {
        let res = try await performAnalyze(host: host, base64String: base64String, returnAnnotated: returnAnnotated, rawImage: image, targetPrompt: targetPrompt, wantsRelations: wantsRelations)
        if self.activeVerifiedHost != host {
          NSLog("[ThorVision] Successfully connected to host: %@", host)
          self.activeVerifiedHost = host
        }
        return res
      } catch {
        NSLog("[ThorVision] Host %@ failed: %@, trying next available host", host, error.localizedDescription)
        if self.activeVerifiedHost == host {
          self.activeVerifiedHost = nil
        }
        lastThrownError = error
      }
    }

    throw lastThrownError ?? NSError(domain: "ThorVision", code: -1009, userInfo: [NSLocalizedDescriptionKey: "All Thor Vision hosts unreachable"])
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
      "conf_threshold": 0.25,
      "model": isGrounding ? "locate-anything-3b" : "yolo-ambient",
      "route": wantsRelations ? "relate-graph" : (isGrounding ? "locate-grounding" : "fast-ambient")
    ]

    if wantsRelations {
      // SAM segments the whole frame before the relation model runs; measured
      // ~29s warm and ~47s cold on Thor.
      request.timeoutInterval = 120
    } else if isGrounding {
      payload["prompt"] = prompt
      // Grounding runs for seconds; the ambient default would abort it.
      request.timeoutInterval = 45
    } else {
      // Live ambient scan stream:
      // If attempting a local IP on a foreign Wi-Fi, time out fast so we immediately failover to public HTTPS!
      if host.contains("192.168.") || host.contains("10.") || host.contains("172.") {
        request.timeoutInterval = 2.5
      } else {
        request.timeoutInterval = 5.0
      }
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

    let hosts = candidateHosts
    var lastError: Error?

    for host in hosts {
      do {
        let res = try await performThorChat(host: host, payload: payload)
        if self.activeVerifiedHost != host {
          NSLog("[ThorVision] Chat successfully connected to host: %@", host)
          self.activeVerifiedHost = host
        }
        return res
      } catch {
        NSLog("[ThorVision] Chat host %@ error (%@), trying next host", host, error.localizedDescription)
        if self.activeVerifiedHost == host {
          self.activeVerifiedHost = nil
        }
        lastError = error
      }
    }

    throw lastError ?? NSError(domain: "ThorVision", code: -1009, userInfo: [NSLocalizedDescriptionKey: "All Thor Chat hosts unreachable"])
  }

  /// Multimodal completion with Thor YOLO + Supervision + LLM returning both text and direct audio
  public func askThorConversationWithAudio(
    messages: [[String: String]],
    image: UIImage? = nil
  ) async throws -> (text: String, audio: Data?) {
    var formattedMessages: [[String: Any]] = []

    // Ensure EDITH coworker identity & system access is enforced
    formattedMessages.append([
      "role": "system",
      "content": "You are Edith, an intelligent, friendly AI coworker and software engineering partner collaborating with the user in a live 1:1 video call via smart glasses. You run on the user's Thor GPU server and are connected to their Agent Zero agent and cloud servers. You DO have full access to Thor and Agent Zero. NEVER invent fictional military thermal sensors, perimeter breaches, or fake kitchen dispensers. Speak naturally, warmly, and concisely in 1-2 spoken sentences as a real coworker. If the user asks about Thor, Agent Zero, or cloud deployments, confirm and answer factually."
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
      "max_tokens": 350,
      "temperature": 0.2,
      "return_audio": true
    ]

    let hosts = candidateHosts
    var lastError: Error?

    for host in hosts {
      do {
        let res = try await performThorChatWithAudio(host: host, payload: payload)
        if self.activeVerifiedHost != host {
          NSLog("[ThorVision] Chat successfully connected to host: %@", host)
          self.activeVerifiedHost = host
        }
        return res
      } catch {
        NSLog("[ThorVision] Chat host %@ error (%@), trying next host", host, error.localizedDescription)
        if self.activeVerifiedHost == host {
          self.activeVerifiedHost = nil
        }
        lastError = error
      }
    }

    throw lastError ?? NSError(domain: "ThorVision", code: -1009, userInfo: [NSLocalizedDescriptionKey: "All Thor Chat hosts unreachable"])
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
    request.timeoutInterval = 60.0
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
      var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
      text = text.replacingOccurrences(of: "J.A.R.V.I.S.", with: "EDITH")
      text = text.replacingOccurrences(of: "JARVIS", with: "EDITH")
      text = text.replacingOccurrences(of: "Jarvis", with: "EDITH")
      var audioData: Data? = nil
      if let audioB64 = json["audio_base64"] as? String, !audioB64.isEmpty {
        audioData = Data(base64Encoded: audioB64)
      }
      if !text.isEmpty {
        return (text, audioData)
      }
    }

    throw NSError(domain: "ThorVision", code: 204, userInfo: [NSLocalizedDescriptionKey: "Empty or invalid response from Thor server."])
  }

  /// Synthesizes speech using Thor Voice Server (Piper on 8189 or Qwen3-TTS on 8200)
  public func fetchThorVoiceAudio(text: String) async throws -> Data {
    let cleanText = text.replacingOccurrences(of: "\n", with: " ")
    let formBody = "text=" + (cleanText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanText)
    guard let bodyData = formBody.data(using: .utf8) else {
      throw NSError(domain: "ThorVoice", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid text encoding"])
    }

    // 1. Try public vision gateway or verified host /tts endpoint (works on all networks)
    if let gatewayUrl = URL(string: "\(baseURL)/tts") {
      var gateReq = URLRequest(url: gatewayUrl)
      gateReq.httpMethod = "POST"
      gateReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      gateReq.networkServiceType = .responsiveAV
      gateReq.timeoutInterval = 6.0
      gateReq.httpBody = bodyData
      if let (gData, gResp) = try? await session.data(for: gateReq),
         let gHttp = gResp as? HTTPURLResponse, gHttp.statusCode == 200, gData.count > 100 {
        return gData
      }
    }

    // 2. Try fast Piper voice on local LAN 8189 (sub-second synthesis if at home)
    if let piperUrl = URL(string: "\(Secrets.thorPiperVoiceHost)/tts") {
      var piperReq = URLRequest(url: piperUrl)
      piperReq.httpMethod = "POST"
      piperReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      piperReq.networkServiceType = .responsiveAV
      piperReq.timeoutInterval = 4.0
      piperReq.httpBody = bodyData
      if let (pData, pResp) = try? await session.data(for: piperReq),
         let pHttp = pResp as? HTTPURLResponse, pHttp.statusCode == 200, pData.count > 100 {
        return pData
      }
    }

    // 3. Try Qwen3-TTS on local LAN 8200
    if let qwenUrl = URL(string: "\(Secrets.thorVoiceHost)/tts") {
      var qwenReq = URLRequest(url: qwenUrl)
      qwenReq.httpMethod = "POST"
      qwenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      qwenReq.networkServiceType = .responsiveAV
      qwenReq.timeoutInterval = 6.0
      qwenReq.httpBody = bodyData
      if let (qData, qResp) = try? await session.data(for: qwenReq),
         let qHttp = qResp as? HTTPURLResponse, qHttp.statusCode == 200, qData.count > 100 {
        return qData
      }
    }

    throw NSError(domain: "ThorVoice", code: 500, userInfo: [NSLocalizedDescriptionKey: "TTS audio synthesis failed"])
  }

  /// Response from the chained TTS + LivePortrait endpoint.
  public struct AvatarSpeechResult {
    public let audioData: Data
    public let frameImages: [String]  // base64 JPEG frames
    public let fps: Int
  }

  /// Fetches synthesized speech audio AND animated avatar frames from Thor in one round-trip.
  /// Falls back to audio-only (empty frames) if LivePortrait is offline.
  public func fetchAvatarSpeech(text: String) async throws -> AvatarSpeechResult {
    let payload: [String: Any] = ["text": text]
    let jsonData = try JSONSerialization.data(withJSONObject: payload)

    guard let url = URL(string: "\(baseURL)/v1/avatar/speak") else {
      throw NSError(domain: "ThorAvatar", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid avatar URL"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.networkServiceType = .responsiveAV
    request.timeoutInterval = 12.0
    request.httpBody = jsonData

    let (data, response) = try await session.data(for: request)

    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      throw NSError(domain: "ThorAvatar", code: 502, userInfo: [NSLocalizedDescriptionKey: "Avatar speak endpoint failed"])
    }

    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let audiob64 = json["audio_base64"] as? String,
          let audioBytes = Data(base64Encoded: audiob64) else {
      throw NSError(domain: "ThorAvatar", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid avatar response"])
    }

    let frames = (json["frames"] as? [String]) ?? []
    let fps = (json["fps"] as? Int) ?? 25

    return AvatarSpeechResult(audioData: audioBytes, frameImages: frames, fps: fps)
  }

  // MARK: - Agent 0 (Autonomous Task Agent)

  /// Delegate a complex multi-step task to Thor Agent 0.
  /// Agent 0 can execute shell commands, write code, browse the web, and coordinate
  /// multi-step workflows autonomously.
  public func agentZeroExecute(
    taskDescription: String,
    context: [String: String] = [:]
  ) async throws -> String {
    var messages: [[String: String]] = [
      ["role": "system", "content": """
        You are Agent 0, EDITH's autonomous task execution agent running on Thor infrastructure.
        You have access to shell, code execution, web browsing, and file system tools.
        Execute the user's task autonomously and report progress clearly.
        If the task requires multiple steps, break them down and execute sequentially.
        Report final results concisely.
      """],
      ["role": "user", "content": taskDescription]
    ]

    // Add context if provided
    if !context.isEmpty {
      let contextStr = context.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
      messages.append(["role": "system", "content": "Task context:\n\(contextStr)"])
    }

    let (response, _) = try await askThorConversationWithAudio(
      messages: messages,
      image: nil
    )
    return response
  }

  // MARK: - Agent IS (Information Synthesis Agent)

  /// Delegate an information synthesis task to Thor Agent IS.
  /// Agent IS researches, synthesizes information from multiple sources,
  /// and provides comprehensive, well-structured answers with citations.
  public func agentISSynthesize(
    query: String,
    sources: [String] = []
  ) async throws -> String {
    var messages: [[String: String]] = [
      ["role": "system", "content": """
        You are Agent IS (Information Synthesis), EDITH's research and analysis agent.
        Synthesize information from available sources into comprehensive answers.
        Cite sources where possible, structure your response clearly,
        and distinguish between facts and inferences.
      """],
      ["role": "user", "content": query]
    ]

    if !sources.isEmpty {
      let sourcesStr = sources.joined(separator: "\n")
      messages.append(["role": "system", "content": "Available sources:\n\(sourcesStr)"])
    }

    let (response, _) = try await askThorConversationWithAudio(
      messages: messages,
      image: nil
    )
    return response
  }

  // MARK: - Thor Conversation Helpers for Autonomous Agent

  /// Send a conversation to Thor with optional image and return text + audio.
  /// This is the primary method used by AutonomousAgent for LLM reasoning.
  public func thorConverse(
    messages: [[String: String]],
    image: UIImage? = nil
  ) async throws -> (text: String, audio: Data?) {
    return try await askThorConversationWithAudio(messages: messages, image: image)
  }
}

