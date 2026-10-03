//
// EDITHVoiceAssistant.swift
// VisionClaw - Smart Glasses E.D.I.T.H. Voice Assistant
//
// Always-Awake Continuous Conversational Assistant:
// No wake word required. When active, it continuously listens to the user.
// As the user speaks, it understands and speaks back immediately.
// When paused, it completely pauses and stops all listening.
//

import AVFoundation
import Foundation
import Speech
import SwiftUI
import UIKit

public enum EDITHState: String {
  case idle = "Paused"
  case listening = "Listening"
  case thinking = "Thinking"
  case speaking = "Speaking"
}

@MainActor
public class EDITHVoiceAssistant: NSObject, ObservableObject {
  public static let shared = EDITHVoiceAssistant()

  // Published State for UI
  @Published public var state: EDITHState = .idle
  @Published public var isVoiceActive: Bool = false
  @Published public var userTranscript: String = ""
  @Published public var edithResponse: String = ""
  @Published public var lastSpokenText: String = ""
  @Published public var audioLevel: Float = 0.0
  @Published public var errorMessage: String?

  // Frame provider callback (injected by active view)
  public var getVisualFrame: (() -> UIImage?)?

  // Audio & Speech Components
  private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private let audioEngine = AVAudioEngine()
  private let speechSynthesizer = AVSpeechSynthesizer()
  private var audioPlayer: AVAudioPlayer?

  // Silence endpointing timer
  private var silenceTimer: Timer?
  private var isQueryInFlight: Bool = false
  private var isEDITHSpeaking: Bool = false
  private var isMutedPostSpeech: Bool = false
  private var isRestartingRecognizer: Bool = false
  private var lastRecognizerErrorTime: Date = .distantPast
  private var lastProcessedQuery: String = ""
  private var lastProcessedQueryTime: Date = .distantPast

  // Conversational Multi-Turn History
  private var conversationHistory: [[String: String]] = []

  override private init() {
    super.init()
    speechSynthesizer.delegate = self
  }

  // MARK: - Lifecycle & Permissions

  public func requestPermissions() async -> Bool {
    let speechStatus = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { status in
        continuation.resume(returning: status == .authorized)
      }
    }

    let micStatus: Bool
    if #available(iOS 17.0, *) {
      micStatus = await withCheckedContinuation { continuation in
        AVAudioApplication.requestRecordPermission { granted in
          continuation.resume(returning: granted)
        }
      }
    } else {
      micStatus = await withCheckedContinuation { continuation in
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
          continuation.resume(returning: granted)
        }
      }
    }

    return speechStatus && micStatus
  }

  public func startEDITH() async {
    guard !isVoiceActive else { return }

    let permitted = await requestPermissions()
    guard permitted else {
      errorMessage = "Microphone or Speech Recognition permission denied."
      return
    }

    do {
      try setupAudioSession()
      try installAudioTapAndStartEngine()
      try startRecognitionTask()
      isVoiceActive = true
      state = .listening
      userTranscript = ""
      NSLog("[EDITH] Always-awake continuous loop started. Listening to user speech...")
    } catch {
      errorMessage = "Failed to start EDITH: \(error.localizedDescription)"
      NSLog("[EDITH] Start error: %@", error.localizedDescription)
    }
  }

  public func stopEDITH() {
    silenceTimer?.invalidate()
    silenceTimer = nil

    recognitionTask?.cancel()
    recognitionTask = nil
    recognitionRequest?.endAudio()
    recognitionRequest = nil

    if audioEngine.isRunning {
      audioEngine.stop()
      audioEngine.inputNode.removeTap(onBus: 0)
    }

    speechSynthesizer.stopSpeaking(at: .immediate)
    audioPlayer?.stop()
    audioPlayer = nil
    isEDITHSpeaking = false
    isVoiceActive = false
    state = .idle
    audioLevel = 0.0
    userTranscript = ""
    NSLog("[EDITH] Paused completely. All listening stopped.")
  }

  public func togglePause() {
    if isVoiceActive {
      stopEDITH()
    } else {
      Task {
        await startEDITH()
      }
    }
  }

  // MARK: - Audio Session & Audio Tap

  private func setupAudioSession() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord,
      mode: .voiceChat,
      options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers, .duckOthers]
    )
    try session.setPreferredSampleRate(16000)
    try session.setPreferredIOBufferDuration(0.064)
    try session.setActive(true, options: .notifyOthersOnDeactivation)
  }

  private func installAudioTapAndStartEngine() throws {
    let inputNode = audioEngine.inputNode
    let recordingFormat = inputNode.outputFormat(forBus: 0)

    inputNode.removeTap(onBus: 0)
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
      guard let self = self else { return }
      guard self.isVoiceActive else { return }
      guard buffer.frameLength > 0 else { return }
      guard let channelData = buffer.floatChannelData?[0] else { return }

      // Compute audio level for HUD visual feedback
      let frames = buffer.frameLength
      var sum: Float = 0
      for i in 0..<Int(frames) {
        sum += abs(channelData[i])
      }
      let avg = sum / Float(frames)
      let level = min(1.0, avg * 12.0)

      Task { @MainActor [weak self] in
        self?.audioLevel = level
      }

      // CRITICAL: Mute microphone feed into recognizer while EDITH is speaking
      // or during post-speech cooldown to eliminate echo loops!
      guard !self.isEDITHSpeaking && !self.isMutedPostSpeech else { return }
      guard let request = self.recognitionRequest else { return }
      request.append(buffer)
    }

    audioEngine.prepare()
    try audioEngine.start()
  }

  // MARK: - Speech Recognition Task

  private func startRecognitionTask() throws {
    recognitionTask?.cancel()
    recognitionTask = nil

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    self.recognitionRequest = request

    recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
      guard let self = self else { return }
      Task { @MainActor in
        guard self.isVoiceActive else { return }

        if let result = result {
          let text = result.bestTranscription.formattedString
          self.handleLiveTranscription(text: text, isFinal: result.isFinal)
        }

        if let error = error as? NSError {
          // Non-fatal error throttling (code 203=cancelled, 216=finished)
          if error.code != 203 && error.code != 216 {
            NSLog("[EDITH] Recognizer notice: code=%ld, %@", error.code, error.localizedDescription)
          }

          let now = Date()
          guard now.timeIntervalSince(self.lastRecognizerErrorTime) > 1.5 else { return }
          self.lastRecognizerErrorTime = now

          if self.isVoiceActive && !self.isQueryInFlight && !self.isEDITHSpeaking {
            Task {
              try? await Task.sleep(nanoseconds: 800_000_000)
              if self.isVoiceActive && !self.isQueryInFlight && !self.isEDITHSpeaking {
                try? self.restartListeningTask()
              }
            }
          }
        }
      }
    }
  }

  private func restartListeningTask() throws {
    guard !isRestartingRecognizer else { return }
    guard isVoiceActive else { return }
    isRestartingRecognizer = true
    defer { isRestartingRecognizer = false }

    recognitionRequest?.endAudio()
    recognitionRequest = nil
    recognitionTask?.cancel()
    recognitionTask = nil

    guard isVoiceActive else { return }

    if !audioEngine.isRunning {
      try audioEngine.start()
    }

    try startRecognitionTask()
  }

  // MARK: - Always-Awake Continuous Speech Processing

  private func handleLiveTranscription(text: String, isFinal: Bool) {
    guard isVoiceActive else { return }
    guard !isEDITHSpeaking else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    // Update real-time transcription on UI
    userTranscript = trimmed
    state = .listening

    // Silence endpointing timer: when user stops speaking for 1.0s, trigger AI response
    silenceTimer?.invalidate()
    silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        self.silenceTimer = nil
        guard self.isVoiceActive && !self.isEDITHSpeaking && !self.isMutedPostSpeech else { return }
        let utterance = self.normalizeSTT(self.userTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        if !utterance.isEmpty {
          await self.processEDITHQuery(utterance)
        }
      }
    }

    if isFinal {
      silenceTimer?.invalidate()
      silenceTimer = nil
      Task {
        guard self.isVoiceActive && !self.isEDITHSpeaking && !self.isMutedPostSpeech else { return }
        let utterance = self.normalizeSTT(self.userTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        if !utterance.isEmpty {
          await self.processEDITHQuery(utterance)
        }
      }
    }
  }

  private func normalizeSTT(_ text: String) -> String {
    var s = text
    let dict = [
      "qualifyu": "coolify", "qualify": "coolify", "coolif": "coolify",
      "pink coolify": "ping coolify", "pink ": "ping ", "pin coolify": "ping coolify",
      "the ops": "devops", "vops": "devops"
    ]
    for (k, v) in dict {
      s = s.replacingOccurrences(of: k, with: v, options: .caseInsensitive)
    }
    return s
  }

  private func isVisualQuery(_ query: String) -> Bool {
    let lower = query.lowercased()
    return isLocateQuery(query) || isWhatIsThisQuery(query) || isRelationQuery(query) ||
           lower.contains("look at") || lower.contains("see this") || lower.contains("camera") ||
           lower.contains("what do you see") || lower.contains("what can you see") ||
           lower.contains("in front of me") || lower.contains("describe what")
  }

  /// True only when the user asks to pinpoint something in the current frame,
  /// e.g. "where is my wallet", "find my keys", or "what do you find in the picture".
  /// This is the one path that reaches LocateAnything; everything else is YOLO.
  private func isLocateQuery(_ query: String) -> Bool {
    let lower = query.lowercased()
    if lower.hasPrefix("where is") || lower.hasPrefix("where are") || lower.hasPrefix("where's") { return true }
    if lower.contains("where is") || lower.contains("where are") || lower.contains("where's") { return true }

    let locatePrefixes = ["find ", "locate ", "spot ", "point out ", "show me "]
    if locatePrefixes.contains(where: { lower.hasPrefix($0) || lower.contains(" \($0)") }) {
      return true
    }

    let locateVerbs = ["find", "locate", "point out", "spot", "show me"]
    let imageNouns = ["picture", "image", "photo", "frame", "shot", "view"]
    let hasVerb = locateVerbs.contains { lower.contains($0) }
    let hasNoun = imageNouns.contains { lower.contains($0) }
    return hasVerb && hasNoun
  }

  /// True when the user asks to identify or describe the object in view:
  /// e.g. "what is this", "what am i looking at", "tell me what this is".
  /// Routes to Qwen via Agent Zero with visual telemetry context.
  private func isWhatIsThisQuery(_ query: String) -> Bool {
    let lower = query.lowercased().trimmingCharacters(in: .punctuationCharacters)
    let triggers = [
      "what is this", "what's this", "what is that", "what's that",
      "what am i looking at", "what do i see", "what can you see", "what do you see",
      "identify this", "identify that", "tell me what this is", "describe this", "what am i seeing"
    ]
    return triggers.contains { lower.contains($0) }
  }

  /// True when the user asks how things in the frame relate to each other,
  /// e.g. "what is happening", "describe the scene", "what is on the table".
  /// This is the only path that reaches the scene-graph model.
  private func isRelationQuery(_ query: String) -> Bool {
    let lower = query.lowercased()
    let phrases = [
      "what is happening", "what's happening", "what is going on", "what's going on",
      "describe the scene", "describe what", "relation", "related",
      "how are they", "what is on", "what's on", "who is holding", "what is holding",
      "scene graph", "context",
    ]
    return phrases.contains { lower.contains($0) }
  }

  /// Strips the question scaffolding so only the target object is sent for
  /// grounding: "what do you find in the picture, my keys" -> "my keys".
  private func groundingTarget(from query: String) -> String {
    var t = query.lowercased()
    for phrase in ["what do you find in the", "what can you find in the",
                   "can you find the", "can you find", "do you find",
                   "where is the", "where is", "where are the", "where are",
                   "where's the", "where's",
                   "point out the", "point out", "locate the", "locate",
                   "show me the", "show me", "find the", "find",
                   "spot the", "spot",
                   "in the picture", "in the image", "in the photo",
                   "in the frame", "in this picture", "in this image"] {
      t = t.replacingOccurrences(of: phrase, with: " ")
    }
    t = t.replacingOccurrences(of: "?", with: " ")
    let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? query : cleaned
  }

  /// Detects if the user is asking EDITH to DO something via Agent Zero
  /// (vs just asking a question that Thor LLM can answer).
  private func isAgentTask(_ query: String) -> Bool {
    let lower = query.lowercased()
    let agentKeywords = [
      "search for", "look up", "find me", "open ", "run ", "execute",
      "send ", "download", "install", "create ", "make ", "write ",
      "delete ", "move ", "copy ", "rename", "schedule", "remind",
      "set ", "update ", "browse", "go to", "navigate", "check ",
      "monitor", "track", "deploy", "restart", "stop ", "start ",
      "turn on", "turn off", "list ", "show me the", "get me the",
      "pull up", "open nexus", "agent zero", "on thor", "on the server",
      "coolify", "vops", "test", "repo", "chairman", "git ", "audit",
      "play ", "pause", "next", "previous", "media vault"
    ]
    return agentKeywords.contains { lower.contains($0) }
  }

  // MARK: - Multimodal AI & Spoken Response

  public func askEDITHDirectly(question: String) async {
    userTranscript = question
    await processEDITHQuery(question)
  }

  private func processEDITHQuery(_ query: String) async {
    guard isVoiceActive else { return }
    guard !isQueryInFlight else { return }
    guard !isEDITHSpeaking && !isMutedPostSpeech else { return }

    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedQuery.isEmpty else { return }

    // Guard against acoustic echo loops where the microphone transcribes EDITH's own voice
    let lowerQuery = trimmedQuery.lowercased()
    let lowerLastSpoken = lastSpokenText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if !lowerLastSpoken.isEmpty && (lowerLastSpoken.contains(lowerQuery) || lowerQuery.contains(lowerLastSpoken)) {
      NSLog("[EDITH] Discarded self-echo of assistant's own speech: '%@'", trimmedQuery)
      userTranscript = ""
      state = .listening
      return
    }

    if lowerQuery == lastProcessedQuery.lowercased() && Date().timeIntervalSince(lastProcessedQueryTime) < 3.5 {
      NSLog("[EDITH] Discarded rapid duplicate query loop: '%@'", trimmedQuery)
      userTranscript = ""
      state = .listening
      return
    }

    lastProcessedQuery = trimmedQuery
    lastProcessedQueryTime = Date()
    isQueryInFlight = true
    state = .thinking
    userTranscript = trimmedQuery

    let needsVision = isVisualQuery(trimmedQuery)
    let needsAgent = isAgentTask(trimmedQuery)
    NSLog("[EDITH] Processing: '%@' (vision: %@, agent: %@)", trimmedQuery, needsVision ? "YES" : "NO", needsAgent ? "YES" : "NO")

    var frameImage: UIImage? = nil
    var visionContext: String = ""

    // Grab visual frame if relevant or available from glasses/camera
    frameImage = getVisualFrame?()
    if frameImage == nil && CustomGlassesManager.shared.state == .connected {
      if needsVision {
        let previousImage = CustomGlassesManager.shared.latestCapturedImage
        CustomGlassesManager.shared.triggerAIPhotoCapture()
        for _ in 0..<6 {
          try? await Task.sleep(nanoseconds: 50_000_000)
          if let fresh = CustomGlassesManager.shared.latestCapturedImage, fresh !== previousImage {
            frameImage = fresh
            NSLog("[EDITH] Captured fresh photo from glasses (%dx%d)", Int(fresh.size.width), Int(fresh.size.height))
            break
          }
        }
      }
      if frameImage == nil {
        frameImage = CustomGlassesManager.shared.latestCapturedImage
      }
    }
    visionContext = ThorVisionClient.shared.lastResult?.summaryText ?? ThorVisionClient.shared.liveSummary

    // Maintain multi-turn conversation memory (up to 12 turns)
    conversationHistory.append(["role": "user", "content": query])
    if conversationHistory.count > 12 {
      conversationHistory.removeFirst(2)
    }

    do {
      var answer: String
      var directAudio: Data? = nil

      if isRelationQuery(query), let frame = frameImage {
        // --- Scene-graph path: SAM + RelateAnything, one shot ---
        NSLog("[EDITH] Routing to RelateAnything for scene relations")
        let scene = try await ThorVisionClient.shared.analyze(
          image: frame, returnAnnotated: true, wantsRelations: true
        )
        if scene.relations.isEmpty {
          answer = scene.summaryText
        } else {
          let spoken = scene.relations.prefix(3).map(\.phrase).joined(separator: ", and ")
          answer = "I can see \(spoken)."
        }
      } else if isLocateQuery(query), let frame = frameImage {
        // --- Grounding path: the only route that reaches LocateAnything ---
        let target = groundingTarget(from: query)
        NSLog("[EDITH] Routing to LocateAnything for target '%@'", target)
        let located = try await ThorVisionClient.shared.analyze(
          image: frame, returnAnnotated: true, targetPrompt: target
        )
        answer = located.summaryText
      } else if isWhatIsThisQuery(query) {
        // --- Route 2: 'what is this' (Qwen via Thor LLM) with visual context ---
        NSLog("[EDITH] Routing 'what is this' to Thor LLM with vision telemetry")
        (answer, directAudio) = try await ThorVisionClient.shared.askThorConversationWithAudio(
          messages: conversationHistory,
          image: frameImage
        )
      } else if needsAgent {
        // --- Chairman Executive path: Coolify, DevOps, Thor GPU & Viktron AI audit ---
        NSLog("[EDITH] Routing Chairman directive to Thor Executive Gateway")
        (answer, directAudio) = try await ThorVisionClient.shared.askThorConversationWithAudio(
          messages: conversationHistory,
          image: frameImage
        )
      } else {
        // --- Thor LLM path: fast Q&A with vision context via Qwen/LLM ---
        (answer, directAudio) = try await ThorVisionClient.shared.askThorConversationWithAudio(
          messages: conversationHistory,
          image: frameImage
        )
      }

      let sanitizedAnswer = sanitizeResponseText(answer)
      self.edithResponse = sanitizedAnswer
      self.lastSpokenText = sanitizedAnswer
      conversationHistory.append(["role": "assistant", "content": sanitizedAnswer])
      NSLog("[EDITH] Response (%@): %@", needsAgent ? "AgentZero" : "ThorLLM", sanitizedAnswer)

      if let audio = directAudio, !audio.isEmpty {
        playDirectThorAudio(audio, fallbackText: sanitizedAnswer)
      } else {
        speak(text: sanitizedAnswer)
      }
    } catch {
      NSLog("[EDITH] AI error: %@, using fallback", error.localizedDescription)
      let fallback: String
      if !visionContext.isEmpty {
        fallback = "Based on my sensor telemetry, I observe: \(visionContext), Chairman."
      } else {
        fallback = "At your service, Chairman. Thor systems and tactical vision are standing by."
      }
      self.edithResponse = fallback
      conversationHistory.append(["role": "assistant", "content": fallback])
      speak(text: fallback)
    }

    isQueryInFlight = false
  }

  /// Strips robotic signature blocks, markdown, and status summaries for crisp spoken voice
  private func sanitizeResponseText(_ raw: String) -> String {
    var text = raw
      .replacingOccurrences(of: "J.A.R.V.I.S.", with: "EDITH")
      .replacingOccurrences(of: "JARVIS", with: "EDITH")
      .replacingOccurrences(of: "Jarvis", with: "EDITH")

    // Strip parenthetical signature blocks like (EDITH - Executive Tactical AI...)
    if let regex = try? NSRegularExpression(pattern: "\\s*\\([^\\)]*EDITH[^\\)]*\\)", options: [.caseInsensitive]) {
      text = regex.stringByReplacingMatches(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count), withTemplate: "")
    }

    // Filter out metadata and status lines
    let lines = text.components(separatedBy: .newlines)
    var keptLines: [String] = []
    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      let lower = trimmed.lowercased()
      if lower.hasPrefix("status:") || lower.hasPrefix("systems:") || lower.hasPrefix("location:") ||
         lower.hasPrefix("role:") || lower.hasPrefix("core fleet:") || lower.contains("coolify.viktron.ai") ||
         lower.contains("coolify deployment cluster") {
        continue
      }
      keptLines.append(trimmed)
    }

    text = keptLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

    for ch in ["*", "#", "_", "`", "~"] {
      text = text.replacingOccurrences(of: ch, with: "")
    }

    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func formatConversationHistory() -> String {
    guard !conversationHistory.isEmpty else { return "None." }
    return conversationHistory.map { "\($0["role"] == "user" ? "User" : "EDITH"): \($0["content"] ?? "")" }
      .joined(separator: "\n")
  }

  // MARK: - Text-To-Speech (Thor Qwen3-TTS / Piper Voice + Local Neural Fallback)

  public func speak(text: String) {
    guard !text.isEmpty else { return }

    if speechSynthesizer.isSpeaking {
      speechSynthesizer.stopSpeaking(at: .immediate)
    }
    audioPlayer?.stop()

    state = .speaking
    isEDITHSpeaking = true

    // End current recognition audio so mic does not record TTS
    recognitionRequest?.endAudio()

    Task {
      do {
        // 1. Try Thor Voice Server (Qwen3-TTS / Piper)
        let audioData = try await ThorVisionClient.shared.fetchThorVoiceAudio(text: text)
        await MainActor.run {
          guard self.isVoiceActive else {
            self.isEDITHSpeaking = false
            self.state = .idle
            return
          }
          do {
            self.audioPlayer = try AVAudioPlayer(data: audioData)
            self.audioPlayer?.delegate = self
            self.audioPlayer?.play()
            NSLog("[EDITH] Playing voice response via Thor Voice Server (Qwen3-TTS/Piper)")
          } catch {
            self.speakWithLocalNeuralVoice(text: text)
          }
        }
      } catch {
        // 2. Immediate local fallback: iOS British Neural Voice
        await MainActor.run {
          guard self.isVoiceActive else {
            self.isEDITHSpeaking = false
            self.state = .idle
            return
          }
          self.speakWithLocalNeuralVoice(text: text)
        }
      }
    }
  }

  private func playDirectThorAudio(_ audioData: Data, fallbackText: String) {
    guard isVoiceActive else { return }

    if speechSynthesizer.isSpeaking {
      speechSynthesizer.stopSpeaking(at: .immediate)
    }
    audioPlayer?.stop()

    state = .speaking
    isEDITHSpeaking = true
    recognitionRequest?.endAudio()

    do {
      self.audioPlayer = try AVAudioPlayer(data: audioData)
      self.audioPlayer?.delegate = self
      self.audioPlayer?.play()
      NSLog("[EDITH] Playing pre-synthesized sub-second audio directly from Thor")
    } catch {
      NSLog("[EDITH] Audio playback error: %@, falling back to neural voice", error.localizedDescription)
      speakWithLocalNeuralVoice(text: fallbackText)
    }
  }

  private func speakWithLocalNeuralVoice(text: String) {
    let cleanText = text
      .replacingOccurrences(of: "J.A.R.V.I.S.", with: "EDITH")
      .replacingOccurrences(of: "JARVIS", with: "EDITH")
      .replacingOccurrences(of: "Jarvis", with: "EDITH")

    let utterance = AVSpeechUtterance(string: cleanText)

    // Select E.D.I.T.H. tactical female voice (prefer Ava, Samantha, or primary en-US female voice)
    let voices = AVSpeechSynthesisVoice.speechVoices()
    let edithVoice = voices.first(where: { $0.identifier.contains("Ava") || $0.name.contains("Ava") })
      ?? voices.first(where: { $0.identifier.contains("Samantha") || $0.name.contains("Samantha") })
      ?? voices.first(where: { $0.language == "en-US" && $0.gender == .female })
      ?? voices.first(where: { $0.language.starts(with: "en") && $0.gender == .female })
      ?? AVSpeechSynthesisVoice(language: "en-US")

    utterance.voice = edithVoice
    utterance.rate = 0.52
    utterance.pitchMultiplier = 1.05
    utterance.volume = 1.0
    speechSynthesizer.speak(utterance)
  }

  public func interrupt() {
    if speechSynthesizer.isSpeaking {
      speechSynthesizer.stopSpeaking(at: .immediate)
    }
    audioPlayer?.stop()
    isEDITHSpeaking = false
    isMutedPostSpeech = false
    state = isVoiceActive ? .listening : .idle
  }

  private func handleSpeechCompleted() {
    isEDITHSpeaking = false
    isMutedPostSpeech = true
    userTranscript = ""

    // 700ms cooldown to let room acoustics and speaker echo settle before opening microphone
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self = self else { return }
      self.isMutedPostSpeech = false
      guard self.isVoiceActive else {
        self.state = .idle
        return
      }
      self.state = .listening
      self.userTranscript = ""
      try? self.restartListeningTask()
    }
  }
}

// MARK: - AVSpeechSynthesizerDelegate

extension EDITHVoiceAssistant: AVSpeechSynthesizerDelegate {
  nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    Task { @MainActor in
      self.state = .speaking
      self.isEDITHSpeaking = true
    }
  }

  nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in
      self.handleSpeechCompleted()
    }
  }

  nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor in
      self.handleSpeechCompleted()
    }
  }
}

// MARK: - AVAudioPlayerDelegate (Thor Voice Audio)

extension EDITHVoiceAssistant: AVAudioPlayerDelegate {
  nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      self.handleSpeechCompleted()
    }
  }

  nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    Task { @MainActor in
      self.handleSpeechCompleted()
    }
  }
}
