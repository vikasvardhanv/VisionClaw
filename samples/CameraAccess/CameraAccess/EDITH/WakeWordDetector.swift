//
// WakeWordDetector.swift
// VisionClaw - Always-on wake word detection for EDITH autonomous mode
//

import Foundation
import Speech
import AVFoundation

/// Wake word states
public enum WakeWordState: String {
  case listening = "Listening for wake word"
  case detected = "Wake word detected"
  case active = "Autonomous mode active"
  case inactive = "Autonomous mode inactive"
}

/// Configuration for wake word detection
public struct WakeWordConfig {
  public let wakeWords: [String]
  public let sensitivity: Float  // 0.0 to 1.0
  public let cooldownSeconds: TimeInterval
  public let requirePressToTalk: Bool

  public static let `default` = WakeWordConfig(
    wakeWords: ["hey edith", "edith", "ok edith"],
    sensitivity: 0.7,
    cooldownSeconds: 2.0,
    requirePressToTalk: false
  )
}

/// Result of wake word detection
public struct WakeWordEvent {
  public let wakeWord: String
  public let timestamp: Date
  public let confidence: Float
}

/// Detects wake words using on-device SFSpeechRecognizer continuous recognition.
/// Runs in the background and fires a callback when a wake word is recognized.
@MainActor
public final class WakeWordDetector: NSObject, ObservableObject {
  public static let shared = WakeWordDetector()

  @Published public var state: WakeWordState = .inactive
  @Published public var isMicrophoneAuthorized = false
  @Published public var lastWakeWordEvent: WakeWordEvent?

  private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private let audioEngine = AVAudioEngine()

  private var config: WakeWordConfig = .default
  private var lastWakeWordTime: Date = .distantPast
  private var onWakeWordDetected: ((WakeWordEvent) -> Void)?

  private var isListening = false

  private override init() {
    super.init()
    checkPermissions()
  }

  // MARK: - Permissions

  private func checkPermissions() {
    let speechStatus = SFSpeechRecognizer.authorizationStatus()
    let micStatus = AVAudioSession.sharedInstance().recordPermission

    isMicrophoneAuthorized = (speechStatus == .authorized && micStatus == .granted)

    if speechStatus != .authorized {
      SFSpeechRecognizer.requestAuthorization { [weak self] status in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.isMicrophoneAuthorized = (status == .authorized && AVAudioSession.sharedInstance().recordPermission == .granted)
          if self.isMicrophoneAuthorized {
            self.state = .listening
          }
        }
      }
    } else if micStatus == .granted {
      state = .listening
    }
  }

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

    let granted = speechStatus && micStatus
    isMicrophoneAuthorized = granted
    state = granted ? .listening : .inactive
    return granted
  }

  // MARK: - Start / Stop

  /// Start continuous wake word listening. Call this when autonomous mode is enabled.
  public func startListening(config: WakeWordConfig = .default, onDetected: @escaping (WakeWordEvent) -> Void) {
    guard isMicrophoneAuthorized else {
      state = .inactive
      return
    }

    self.config = config
    self.onWakeWordDetected = onDetected
    isListening = true
    state = .listening

    do {
      try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth])
      try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)

      recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
      recognitionRequest?.shouldReportPartialResults = true
      recognitionRequest?.taskHint = .dictation

      guard let recognitionRequest = recognitionRequest else {
        state = .inactive
        return
      }

      recognitionTask = speechRecognizer?.recognitionTask(with: recognitionRequest) { [weak self] result, error in
        guard let self = self else { return }

        if let result = result {
          let text = result.bestTranscription.formattedString.lowercased()
          self.processWakeWord(text: text)
        }

        if let error = error as NSError? {
          // Non-fatal errors (e.g. 203 cancelled, 216 finished) are expected during continuous listening
          if error.code != 203 && error.code != 216 {
            NSLog("[WakeWord] Recognizer notice: code=%ld %@", error.code, error.localizedDescription)
          }
          if self.isListening {
            // Auto-restart on transient errors
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
              guard let self else { return }
              if self.isListening {
                self.restartListening()
              }
            }
          }
        }
      }

      let inputNode = audioEngine.inputNode
      let recordingFormat = inputNode.outputFormat(forBus: 0)
      inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
        self.recognitionRequest?.append(buffer)
      }

      audioEngine.prepare()
      try audioEngine.start()

      NSLog("[WakeWord] Continuous listening started")
    } catch {
      NSLog("[WakeWord] Failed to start listening: %@", error.localizedDescription)
      state = .inactive
    }
  }

  /// Stop wake word listening
  public func stopListening() {
    isListening = false
    recognitionTask?.cancel()
    recognitionTask = nil
    recognitionRequest?.endAudio()
    recognitionRequest = nil
    audioEngine.stop()
    audioEngine.inputNode.removeTap(onBus: 0)
    state = .inactive
    NSLog("[WakeWord] Listening stopped")
  }

  private func restartListening() {
    stopListening()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self else { return }
      if self.isListening {
        self.startListening(config: self.config, onDetected: self.onWakeWordDetected ?? { _ in })
      }
    }
  }

  // MARK: - Wake word processing

  private func processWakeWord(text: String) {
    guard isListening else { return }

    let now = Date()
    guard now.timeIntervalSince(lastWakeWordTime) > config.cooldownSeconds else { return }

    for wakeWord in config.wakeWords {
      if text.contains(wakeWord) {
        let confidence: Float = text == wakeWord ? 1.0 : 0.8
        lastWakeWordTime = now

        let event = WakeWordEvent(wakeWord: wakeWord, timestamp: now, confidence: confidence)
        lastWakeWordEvent = event
        state = .detected

        NSLog("[WakeWord] Detected: '%@' (confidence: %.2f)", wakeWord, confidence)

        // Notify listener
        onWakeWordDetected?(event)

        // Transition to active after a brief moment
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
          guard let self else { return }
          self.state = .active
        }
        break
      }
    }
  }

  /// Call when the autonomous task completes or user cancels, returning to listening state
  public func returnToListening() {
    guard isListening else { return }
    state = .listening
  }
}
