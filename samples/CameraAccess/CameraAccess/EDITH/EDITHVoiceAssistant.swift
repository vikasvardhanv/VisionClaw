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

public struct CoworkerTask: Identifiable, Equatable {
  public let id: String
  public let title: String
  public var detail: String
  public var status: TaskStatus
  public let timestamp: Date
  public var latencyMs: Double?

  public enum TaskStatus: String {
    case queued = "QUEUED"
    case running = "RUNNING"
    case completed = "DONE"
    case failed = "FAILED"
  }

  public init(
    id: String = UUID().uuidString,
    title: String,
    detail: String,
    status: TaskStatus = .running,
    timestamp: Date = Date(),
    latencyMs: Double? = nil
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.status = status
    self.timestamp = timestamp
    self.latencyMs = latencyMs
  }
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

  // Live Coworker & Meeting State
  @Published public var coworkerStatus: String = "In 1:1 meeting with Vikash"
  @Published public var meetingDurationFormatted: String = "00:00"
  @Published public var activeTasks: [CoworkerTask] = [
    CoworkerTask(title: "DevOps Observability", detail: "Connected to Thor GPU & Coolify VPS", status: .completed, latencyMs: 142),
    CoworkerTask(title: "Smart Glasses Audio Tap", detail: "Stereo 16kHz continuous speech channel ready", status: .completed, latencyMs: 38)
  ]
  @Published public var facialBlendshapes: [String: Float] = [:]

  // MARK: - Autonomous Mode
  @Published public var isAutonomousMode: Bool = false
  @Published public var autonomousTaskStatus: String = "Idle"
  @Published public var autonomousLastResult: String = ""

  private var wakeWordDetector: WakeWordDetector?
  private var autonomousAgent: AutonomousAgent?
  private var wakeWordHandlerTask: Task<Void, Never>?

  private var meetingTimer: Timer?
  private var meetingStartTime: Date = Date()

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

    // Initialize autonomous agent if not already done
    if autonomousAgent == nil {
      let agent = AutonomousAgent.shared
      agent.initialize(
        vpsHost: SettingsManager.shared.thorVisionHost.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: "").components(separatedBy: ":").first ?? "",
        vpsPort: 22,
        vpsUsername: "root",
        vpsAuthMethod: .password("")
      )
      autonomousAgent = agent
      wakeWordDetector = WakeWordDetector.shared
      
      // Set up wake word handler
      autonomousAgent?.setWakeWordHandler { [weak self] in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.handleWakeWordDetected()
        }
      }
    }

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
      coworkerStatus = "In 1:1 meeting with Vikash"
      meetingStartTime = Date()
      startMeetingTimer()
      NSLog("[EDITH] Always-awake continuous loop started. Listening to user speech...")
    } catch {
      errorMessage = "Failed to start EDITH: \(error.localizedDescription)"
      NSLog("[EDITH] Start error: %@", error.localizedDescription)
    }
  }

  public func stopEDITH() {
    silenceTimer?.invalidate()
    silenceTimer = nil
    meetingTimer?.invalidate()
    meetingTimer = nil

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
    stopAudioMetering()
    isEDITHSpeaking = false
    isVoiceActive = false
    state = .idle
    audioLevel = 0.0
    userTranscript = ""
    coworkerStatus = "Paused (Meeting on hold)"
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

  // MARK: - Coworker Meeting & Task Tracking Helpers

  private func startMeetingTimer() {
    meetingTimer?.invalidate()
    meetingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self, self.isVoiceActive else { return }
        let elapsed = Int(Date().timeIntervalSince(self.meetingStartTime))
        let minutes = elapsed / 60
        let seconds = elapsed % 60
        self.meetingDurationFormatted = String(format: "%02d:%02d", minutes, seconds)
      }
    }
  }

  public func trackTask(title: String, detail: String) -> String {
    let id = UUID().uuidString
    let task = CoworkerTask(id: id, title: title, detail: detail, status: .running, timestamp: Date())
    activeTasks.insert(task, at: 0)
    if activeTasks.count > 12 {
      activeTasks.removeLast()
    }
    return id
  }

  public func completeTask(id: String, success: Bool, detail: String? = nil, latencyMs: Double? = nil) {
    if let index = activeTasks.firstIndex(where: { $0.id == id }) {
      activeTasks[index].status = success ? .completed : .failed
      if let detail = detail {
        activeTasks[index].detail = detail
      }
      if let latencyMs = latencyMs {
        activeTasks[index].latencyMs = latencyMs
      }
    }
  }

  // MARK: - Audio Session & Audio Tap

  // MARK: - Audio Routing & Session Setup

  private func configureAudioSession() {
    let session = AVAudioSession.sharedInstance()
    // Permit Bluetooth and A2DP high-fidelity audio, with defaultToSpeaker as fallback when disconnected
    let options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    try? session.setPreferredSampleRate(16000)
    try? session.setPreferredIOBufferDuration(0.064)

    // Route preferentially to Bluetooth if smart glasses or Bluetooth headset are connected
    if let btInput = session.availableInputs?.first(where: {
      $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE
    }) {
      try? session.setPreferredInput(btInput)
      NSLog("[EDITH] Preferred Bluetooth audio route set: %@", btInput.portName)
    }

    // Always reset output port override to .none so iOS routes audio to the Bluetooth device!
    // NEVER call .overrideOutputAudioPort(.speaker) because that overrides and disables Bluetooth!
    try? session.overrideOutputAudioPort(.none)
    try? session.setActive(true, options: .notifyOthersOnDeactivation)
  }

  private func setupAudioSession() throws {
    configureAudioSession()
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
  // handleLiveTranscription is defined in the Wake Word & Autonomous Command Handling section above

  private func isMeaningfulSpeech(_ text: String) -> Bool {
    let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.count < 2 { return false }
    let noiseTokens: Set<String> = ["he", "um", "uh", "ah", "eh", "er", "hm", "hmm", "a", "an", "the"]
    if noiseTokens.contains(lower) { return false }
    return true
  }

  private func normalizeSTT(_ text: String) -> String {
    var s = text
    let dict = [
      "qualifyu": "coolify", "qualify": "coolify", "coolif": "coolify", "cool if I": "coolify", "cool if you": "coolify",
      "pink coolify": "ping coolify", "pink ": "ping ", "pin coolify": "ping coolify",
      "the ops": "devops", "vops": "devops",
      "loan for": "loomfold", "loan fold": "loomfold", "local food": "loomfold",
      "long fold": "loomfold", "room fold": "loomfold", "bloom fold": "loomfold",
      "loom fold": "loomfold", "loom hold": "loomfold",
      "pick the vpn": "ping vps", "pink the vpn": "ping vps", "pink vps": "ping vps", "pin vps": "ping vps",
      "pick vpn": "ping vps", "ping the vpn": "ping vps", "ping vpn": "ping vps", "pick the vps": "ping vps",
      "the source of the bridge": "the source of the breach", "source of the bridge": "source of the breach",
      "soil did it": "soildidit", "soul sync": "soulsync", "aura guide": "auraguide"
    ]
    for (k, v) in dict {
      s = s.replacingOccurrences(of: k, with: v, options: .caseInsensitive)
    }
    return s
  }

  // MARK: - Wake Word & Autonomous Command Handling

  /// Enable autonomous mode with wake word detection ("Hey Edith").
  public func enableAutonomousMode() {
    isAutonomousMode = true
    autonomousTaskStatus = "Autonomous mode enabled"
    // Wake words are matched on the always-on transcript (handleLiveTranscription).
    // WakeWordDetector must not start: its second AVAudioEngine fails with AUIOClient 2003329396.
    NSLog("[EDITH] Autonomous mode enabled with wake word detection")
  }

  /// Disable autonomous mode and stop wake word listening
  public func disableAutonomousMode() {
    isAutonomousMode = false
    autonomousTaskStatus = "Autonomous mode disabled"
    wakeWordDetector?.stopListening()
    wakeWordHandlerTask?.cancel()
    wakeWordHandlerTask = nil
    NSLog("[EDITH] Autonomous mode disabled")
  }

  /// Called when wake word is detected - transitions to command-listening state
  private func handleWakeWordDetected(event: WakeWordEvent? = nil) {
    guard isAutonomousMode else { return }

    let word = event?.wakeWord ?? "Edith"
    autonomousTaskStatus = "Wake word heard: \(word) - listening for command"
    lastSpokenText = ""

    // Start listening for the next utterance as a command
    wakeWordHandlerTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s for user to start speaking
      guard let self else { return }
      self.autonomousTaskStatus = "Listening for your command..."
    }
  }

  /// Process a recognized utterance as either a normal query or an autonomous command.
  /// When autonomous mode is on and we just heard the wake word, route to AutonomousAgent.
  func handleLiveTranscription(text: String, isFinal: Bool) {
    guard isVoiceActive else { return }
    guard !isEDITHSpeaking else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    userTranscript = trimmed
    state = .listening

    // Wake word check on the always-on transcript. Runs before the command gate.
    if isAutonomousMode && wakeWordHandlerTask == nil {
      let lower = trimmed.lowercased()
      if WakeWordConfig.default.wakeWords.contains(where: { lower.contains($0) }) {
        handleWakeWordDetected()
        return
      }
    }

    // After the wake word, route the next final utterance to the autonomous agent.
    // Strip the wake phrase so it is not sent as part of the command.
    if isAutonomousMode && wakeWordHandlerTask != nil && isFinal {
      let command = WakeWordConfig.default.wakeWords
        .reduce(trimmed) { $0.replacingOccurrences(of: $1, with: "", options: .caseInsensitive) }
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !command.isEmpty else { return }
      wakeWordHandlerTask?.cancel()
      wakeWordHandlerTask = nil
      wakeWordDetector?.returnToListening()

      Task {
        await processAutonomousCommand(command)
      }
      return
    }

    // Normal EDITH flow: silence endpointing → AI response
    silenceTimer?.invalidate()
    silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        self.silenceTimer = nil
        guard self.isVoiceActive && !self.isEDITHSpeaking && !self.isMutedPostSpeech else { return }
        let utterance = self.normalizeSTT(self.userTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        if !utterance.isEmpty && self.isMeaningfulSpeech(utterance) {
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
        if !utterance.isEmpty && self.isMeaningfulSpeech(utterance) {
          await self.processEDITHQuery(utterance)
        }
      }
    }
  }

  /// Process a user command through the AutonomousAgent for task execution.
  private func processAutonomousCommand(_ command: String) async {
    guard let agent = autonomousAgent else {
      autonomousTaskStatus = "Autonomous agent not initialized"
      return
    }

    agent.agentStatus = "Planning autonomous task..."
    autonomousTaskStatus = "Planning: \(command)"

    do {
      let task = await agent.processUserQuery(command)

      if task.requiresApproval {
        autonomousTaskStatus = "Task planned - awaiting approval"
        agent.agentStatus = "Awaiting your approval"
        // Auto-approve safe-only tasks
        if task.steps.allSatisfy({ $0.safetyLevel == .safe }) {
          agent.approveTask(task, decision: .approve)
        }
      } else {
        agent.agentStatus = "Executing autonomous task..."
        await agent.executeTask(task)
        autonomousLastResult = task.overallResult ?? "Task completed"
        autonomousTaskStatus = "Task completed"
      }
    } catch {
      autonomousTaskStatus = "Task failed: \(error.localizedDescription)"
      agent.agentStatus = "Autonomous task error"
      NSLog("[EDITH] Autonomous command failed: %@", error.localizedDescription)
    }
  }

  private func isTakePhotoCommand(_ query: String) -> Bool {
    let lower = query.lowercased().trimmingCharacters(in: .punctuationCharacters)
    let triggers = [
      "take a picture", "take picture", "take a photo", "take photo",
      "capture photo", "capture a photo", "snap photo", "snap a photo",
      "snap a picture", "snap picture", "click a picture", "click photo",
      "click a photo", "capture a picture", "take shot", "take a shot"
    ]
    return triggers.contains { lower.contains($0) }
  }

  private func isStartVideoCommand(_ query: String) -> Bool {
    let lower = query.lowercased().trimmingCharacters(in: .punctuationCharacters)
    let triggers = [
      "start recording", "record video", "record a video",
      "start video", "start recording video", "take a video", "capture video"
    ]
    return triggers.contains { lower.contains($0) }
  }

  private func isStopVideoCommand(_ query: String) -> Bool {
    let lower = query.lowercased().trimmingCharacters(in: .punctuationCharacters)
    let triggers = [
      "stop recording", "stop video", "stop recording video",
      "end recording", "finish recording", "pause recording"
    ]
    return triggers.contains { lower.contains($0) }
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

  /// Sends a work request to the gateway's chairman agent, which holds the ops
  /// MCP tools (GitHub, Coolify, ask_ceo). Returns nil when the gateway is not
  /// set up or the call fails, so the caller can fall back to Thor chat.
  private func askChairmanAgent(messages: [[String: String]]) async -> String? {
    let settings = SettingsManager.shared
    let base = settings.cloudGatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !base.isEmpty, !settings.cloudGatewayToken.isEmpty,
          let url = URL(string: base + "/v1/chat/completions") else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 180)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(settings.cloudGatewayToken)", forHTTPHeaderField: "Authorization")
    if settings.chairmanMode { request.setValue("1", forHTTPHeaderField: "X-Chairman") }
    request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": "edith", "messages": messages])
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any],
          let content = message["content"] as? String, !content.isEmpty else {
      NSLog("[EDITH] Chairman agent unavailable; falling back to Thor chat")
      return nil
    }
    return content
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
    let queryStartTime = Date()

    // 1. Direct Voice Command: Take a Picture / Photo
    if isTakePhotoCommand(trimmedQuery) {
      let taskId = trackTask(title: "Smart Glasses Photo Capture", detail: trimmedQuery)
      if CustomGlassesManager.shared.state == .connected {
        coworkerStatus = "Capturing photo from glasses..."
        let previousImage = CustomGlassesManager.shared.latestCapturedImage
        CustomGlassesManager.shared.isUserInitiatedCapture = true
        CustomGlassesManager.shared.triggerAIPhotoCapture()
        var freshPhoto: UIImage? = nil
        for _ in 0..<25 {
          try? await Task.sleep(nanoseconds: 100_000_000)
          if let fresh = CustomGlassesManager.shared.latestCapturedImage, fresh !== previousImage {
            freshPhoto = fresh
            break
          }
        }
        let photo = freshPhoto ?? CustomGlassesManager.shared.latestCapturedImage
        let summary: String
        if let p = photo {
          let res = try? await ThorVisionClient.shared.analyze(image: p, returnAnnotated: true)
          summary = res?.summaryText ?? "Surrounding view captured."
        } else {
          summary = "Surrounding view captured."
        }
        let answer = "Photo captured and saved to your camera roll, sir. In view, \(summary)"
        self.edithResponse = answer
        self.lastSpokenText = answer
        conversationHistory.append(["role": "assistant", "content": answer])
        completeTask(id: taskId, success: true, detail: "Photo saved to Camera Roll", latencyMs: Date().timeIntervalSince(queryStartTime) * 1000.0)
        speak(text: answer)
      } else if let localFrame = getVisualFrame?() {
        UIImageWriteToSavedPhotosAlbum(localFrame, nil, nil, nil)
        let res = try? await ThorVisionClient.shared.analyze(image: localFrame, returnAnnotated: true)
        let summary = res?.summaryText ?? "Surrounding scene captured."
        let answer = "Photo captured from device camera and saved to camera roll, sir. In view, \(summary)"
        self.edithResponse = answer
        self.lastSpokenText = answer
        conversationHistory.append(["role": "assistant", "content": answer])
        completeTask(id: taskId, success: true, detail: "Camera photo saved", latencyMs: Date().timeIntervalSince(queryStartTime) * 1000.0)
        speak(text: answer)
      } else {
        let answer = "Smart glasses are not connected, sir. Please connect your glasses to capture photos."
        self.edithResponse = answer
        self.lastSpokenText = answer
        completeTask(id: taskId, success: false, detail: "Glasses not connected")
        speak(text: answer)
      }
      isQueryInFlight = false
      return
    }

    // 2. Direct Voice Command: Start Video Recording
    if isStartVideoCommand(trimmedQuery) {
      let taskId = trackTask(title: "Smart Glasses Video Recording", detail: trimmedQuery)
      if CustomGlassesManager.shared.state == .connected {
        CustomGlassesManager.shared.startVideoRecording()
        let answer = "Recording video on your smart glasses now, sir."
        self.edithResponse = answer
        self.lastSpokenText = answer
        conversationHistory.append(["role": "assistant", "content": answer])
        completeTask(id: taskId, success: true, detail: "Video recording started")
        speak(text: answer)
      } else {
        let answer = "Smart glasses are not connected, sir. Please connect your glasses to record video."
        self.edithResponse = answer
        self.lastSpokenText = answer
        completeTask(id: taskId, success: false, detail: "Glasses not connected")
        speak(text: answer)
      }
      isQueryInFlight = false
      return
    }

    // 3. Direct Voice Command: Stop Video Recording
    if isStopVideoCommand(trimmedQuery) {
      let taskId = trackTask(title: "Stop Video Recording", detail: trimmedQuery)
      if CustomGlassesManager.shared.state == .connected {
        CustomGlassesManager.shared.stopVideoRecording()
        let answer = "Video recording stopped and saved to glasses storage, sir."
        self.edithResponse = answer
        self.lastSpokenText = answer
        conversationHistory.append(["role": "assistant", "content": answer])
        completeTask(id: taskId, success: true, detail: "Video recording stopped")
        speak(text: answer)
      } else {
        let answer = "Video recording is not currently active, sir."
        self.edithResponse = answer
        self.lastSpokenText = answer
        completeTask(id: taskId, success: false, detail: "Recording not active")
        speak(text: answer)
      }
      isQueryInFlight = false
      return
    }

    let needsVision = isVisualQuery(trimmedQuery)
    let needsAgent = isAgentTask(trimmedQuery)
    NSLog("[EDITH] Processing: '%@' (vision: %@, agent: %@)", trimmedQuery, needsVision ? "YES" : "NO", needsAgent ? "YES" : "NO")

    let taskId: String
    if needsAgent {
      taskId = trackTask(title: "DevOps & Cloud Directive", detail: trimmedQuery)
      coworkerStatus = "Executing directive on Thor & Coolify..."
    } else if needsVision {
      taskId = trackTask(title: "Glasses Scene Analysis", detail: trimmedQuery)
      coworkerStatus = "Analyzing scene from smart glasses..."
    } else {
      taskId = trackTask(title: "Coworker Discussion", detail: trimmedQuery)
      coworkerStatus = "Thinking & Synthesizing reply..."
    }

    var frameImage: UIImage? = nil
    var visionContext: String = ""

    // Grab visual frame ONLY when the query requires visual understanding
    frameImage = getVisualFrame?()
    if needsVision && frameImage == nil && CustomGlassesManager.shared.state == .connected {
      let previousImage = CustomGlassesManager.shared.latestCapturedImage
      CustomGlassesManager.shared.triggerAIPhotoCapture()
      for _ in 0..<20 {
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let fresh = CustomGlassesManager.shared.latestCapturedImage, fresh !== previousImage {
          frameImage = fresh
          NSLog("[EDITH] Captured fresh photo for visual query (%dx%d)", Int(fresh.size.width), Int(fresh.size.height))
          break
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
        // --- Chairman path: gateway chairman agent -> ops MCP -> CEO -> Agent Zero ---
        NSLog("[EDITH] Routing work request to the gateway chairman agent")
        if let reply = await askChairmanAgent(messages: conversationHistory) {
          answer = reply
        } else {
          (answer, directAudio) = try await ThorVisionClient.shared.askThorConversationWithAudio(
            messages: conversationHistory,
            image: frameImage
          )
        }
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

      let latency = Date().timeIntervalSince(queryStartTime) * 1000.0
      completeTask(
        id: taskId,
        success: true,
        detail: String(sanitizedAnswer.prefix(60)) + (sanitizedAnswer.count > 60 ? "..." : ""),
        latencyMs: latency
      )
      coworkerStatus = "In 1:1 meeting with Vikash"

      if let audio = directAudio, !audio.isEmpty {
        playDirectThorAudio(audio, fallbackText: sanitizedAnswer)
      } else {
        speak(text: sanitizedAnswer)
      }
    } catch {
      NSLog("[EDITH] AI error: %@, using fallback", error.localizedDescription)
      let latency = Date().timeIntervalSince(queryStartTime) * 1000.0
      completeTask(
        id: taskId,
        success: false,
        detail: "Notice: \(error.localizedDescription)",
        latencyMs: latency
      )
      coworkerStatus = "In 1:1 meeting with Vikash"

      let fallback: String
      if !visionContext.isEmpty {
        fallback = "Looking at what's in front of you, I see: \(visionContext)."
      } else {
        fallback = "I'm right here with you, Vikash. How can I help?"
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
         lower.hasPrefix("role:") || lower.hasPrefix("core fleet:") {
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

  // MARK: - Dedicated Unified E.D.I.T.H. Voice Engine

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
        // 1. Fetch high-quality neural audio from Thor Voice Server (Piper ~35ms)
        let audioData = try await ThorVisionClient.shared.fetchThorVoiceAudio(text: text)
        await MainActor.run {
          guard self.isVoiceActive else {
            self.isEDITHSpeaking = false
            self.state = .idle
            return
          }
          self.playDirectThorAudio(audioData, fallbackText: text)
          NSLog("[EDITH] Playing voice response via Thor Voice Server (%d bytes)", audioData.count)
        }
      } catch {
        // 2. Immediate local fallback: iOS British Neural Voice
        NSLog("[EDITH] Thor voice synthesis error: %@, using local British voice", error.localizedDescription)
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
      configureAudioSession()
      let player = try AVAudioPlayer(data: audioData, fileTypeHint: AVFileType.wav.rawValue)
      player.volume = 1.0
      player.isMeteringEnabled = true
      player.prepareToPlay()
      player.delegate = self
      self.audioPlayer = player
      let didPlay = player.play()
      if didPlay {
        startOutputAudioMetering(player: player)
        NSLog("[EDITH] Playing pre-synthesized audio through glasses/headset (%d bytes)", audioData.count)
      } else {
        NSLog("[EDITH] AVAudioPlayer.play() returned false, falling back to local voice")
        speakWithLocalNeuralVoice(text: fallbackText)
      }
    } catch {
      NSLog("[EDITH] Audio playback error: %@, falling back to neural voice", error.localizedDescription)
      speakWithLocalNeuralVoice(text: fallbackText)
    }
  }

  // MARK: - Real-Time Audio Output Metering & Lip-Sync Drivers

  private var outputMeterTimer: Timer?
  private var speechAnimationTimer: Timer?

  private func startOutputAudioMetering(player: AVAudioPlayer) {
    outputMeterTimer?.invalidate()
    player.isMeteringEnabled = true
    var graceTicks = 0
    var phase: Double = 0.0

    let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        guard self.isEDITHSpeaking else {
          self.stopAudioMetering()
          self.audioLevel = 0.0
          return
        }

        if !player.isPlaying && graceTicks > 15 {
          self.stopAudioMetering()
          self.audioLevel = 0.0
          return
        }
        graceTicks += 1

        player.updateMeters()
        let avgPower = player.averagePower(forChannel: 0)
        let peakPower = player.peakPower(forChannel: 0)

        phase += 0.35
        let naturalSyllable = Float((sin(phase * 3.8) * 0.4 + cos(phase * 7.6) * 0.2 + 0.45))

        if avgPower > -50.0 {
          let linearAvg = max(0.0, min(1.0, Double(avgPower + 45.0) / 45.0))
          let linearPeak = max(0.0, min(1.0, Double(peakPower + 40.0) / 40.0))
          let rawAmp = Float(linearAvg * 0.65 + linearPeak * 0.35)
          self.audioLevel = max(0.15, min(1.0, rawAmp * 0.7 + naturalSyllable * 0.3))
        } else {
          // If hardware metering returns silence due to route, drive with natural speech cadence
          self.audioLevel = max(0.15, min(0.95, naturalSyllable))
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    outputMeterTimer = timer
  }

  private func startSpeechSynthesizerAnimation() {
    speechAnimationTimer?.invalidate()
    var phase: Double = 0.0
    let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self, self.isEDITHSpeaking else {
          self?.speechAnimationTimer?.invalidate()
          self?.speechAnimationTimer = nil
          self?.audioLevel = 0.0
          return
        }
        phase += 0.38
        let syllabicWave = Float((sin(phase * 4.0) * 0.45 + cos(phase * 8.0) * 0.25 + 0.45))
        self.audioLevel = max(0.15, min(1.0, syllabicWave))
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    speechAnimationTimer = timer
  }

  private func stopAudioMetering() {
    outputMeterTimer?.invalidate()
    outputMeterTimer = nil
    speechAnimationTimer?.invalidate()
    speechAnimationTimer = nil
    audioLevel = 0.0
  }

  private func speakWithLocalNeuralVoice(text: String) {
    configureAudioSession()

    let cleanText = text
      .replacingOccurrences(of: "J.A.R.V.I.S.", with: "EDITH")
      .replacingOccurrences(of: "JARVIS", with: "EDITH")
      .replacingOccurrences(of: "Jarvis", with: "EDITH")

    let utterance = AVSpeechUtterance(string: cleanText)

    // Restore refined British voice (en-GB) that sounded great yesterday
    if let britishVoice = AVSpeechSynthesisVoice(language: "en-GB") {
      utterance.voice = britishVoice
    } else {
      utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
    }
    utterance.rate = 0.52
    utterance.pitchMultiplier = 1.02
    utterance.volume = 1.0
    speechSynthesizer.speak(utterance)
  }

  public func interrupt() {
    if speechSynthesizer.isSpeaking {
      speechSynthesizer.stopSpeaking(at: .immediate)
    }
    audioPlayer?.stop()
    stopAudioMetering()
    isEDITHSpeaking = false
    isMutedPostSpeech = false
    state = isVoiceActive ? .listening : .idle
  }

  private func handleSpeechCompleted() {
    stopAudioMetering()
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
      self.startSpeechSynthesizerAnimation()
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
