import Foundation
import AVFoundation
import Speech

/// Local speech pipeline for Claude mode: on-device STT (Apple Speech) + TTS
/// (ElevenLabs if configured, otherwise Apple's AVSpeechSynthesizer).
/// Claude has no native real-time audio API, so we transcribe locally, send
/// text to the gateway, and speak the reply locally.
@MainActor
final class SpeechManager: NSObject, ObservableObject {
  static let shared = SpeechManager()

  // MARK: - STT

  private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private let audioEngine = AVAudioEngine()

  @Published private(set) var isTranscribing = false
  @Published private(set) var transcript = ""
  /// Final transcript ready to send to Claude.
  var onFinalTranscript: ((String) -> Void)?

  private var audioSession: AVAudioSession { AVAudioSession.sharedInstance() }

  /// Request microphone + speech recognition permission, then start streaming
  /// transcription. Results arrive incrementally; the final utterance is
  /// delivered via `onFinalTranscript` when the user stops speaking.
  func startTranscribing() async throws {
    guard SFSpeechRecognizer.authorizationStatus() == .authorized ||
            speechRecognizer?.supportsOnDeviceRecognition == true else {
      throw SpeechError.recognitionNotAvailable
    }

    let micStatus = AVAudioSession.sharedInstance().recordPermission
    guard micStatus == .granted else {
      throw SpeechError.microphoneNotAuthorized
    }

    stopTranscribing()

    recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
    guard let recognitionRequest else { throw SpeechError.requestCreationFailed }

    let inputNode = audioEngine.inputNode
    recognitionRequest.shouldReportPartialResults = true

    recognitionTask = speechRecognizer?.recognitionTask(with: recognitionRequest) { [weak self] result, error in
      guard let self else { return }
      if let result {
        DispatchQueue.main.async {
          self.transcript = result.bestTranscription.formattedString
        }
        if result.isFinal {
          DispatchQueue.main.async {
            self.onFinalTranscript?(result.bestTranscription.formattedString)
          }
        }
      }
      if error != nil || result?.isFinal == true {
        self.stopTranscribing()
      }
    }

    inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputNode.outputFormat(forBus: 0)) { buffer, _ in
      self.recognitionRequest?.append(buffer)
    }

    audioEngine.prepare()
    try audioEngine.start()
    isTranscribing = true
  }

  func stopTranscribing() {
    recognitionTask?.cancel()
    recognitionTask = nil
    recognitionRequest?.endAudio()
    recognitionRequest = nil
    audioEngine.stop()
    audioEngine.inputNode.removeTap(onBus: 0)
    isTranscribing = false
  }

  // MARK: - TTS

  private let synthesizer = AVSpeechSynthesizer()
  private let elevenLabsKey = SettingsManager.shared.elevenLabsAPIKey
  private let elevenLabsVoice = SettingsManager.shared.elevenLabsVoiceID

  /// Speak a text response. Uses ElevenLabs if a key is configured, otherwise
  /// falls back to Apple's built-in TTS.
  func speak(_ text: String) {
    guard !text.isEmpty else { return }

    if !elevenLabsKey.isEmpty {
      speakWithElevenLabs(text)
    } else {
      speakWithAppleTTS(text)
    }
  }

  func stopSpeaking() {
    synthesizer.stopSpeaking(at: .immediate)
  }

  private func speakWithAppleTTS(_ text: String) {
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
    utterance.rate = 0.5
    utterance.pitchMultiplier = 1.0
    utterance.volume = 1.0
    synthesizer.speak(utterance)
  }

  private func speakWithElevenLabs(_ text: String) {
    // Fire-and-forget TTS via ElevenLabs; the audio file is saved to the
    // gateway outbox and played back, or we fall back to Apple TTS on error.
    Task {
      do {
        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(elevenLabsVoice ?? "XB0fDUnXU5powFXDhCwa")") else {
          speakWithAppleTTS(text)
          return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(elevenLabsKey, forHTTPHeaderField: "xi-api-key")
        let body: [String: Any] = [
          "text": String(text.prefix(2000)),
          "model_id": "eleven_flash_v2_5",
          "voice_settings": ["stability": 0.5, "similarity_boost": 0.75],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
          speakWithAppleTTS(text)
          return
        }

        // Write to a temp file and play with AVAudioPlayer
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("elevenlabs-\(UUID().uuidString).mp3")
        try data.write(to: tmpURL)
        try await playAudioFile(at: tmpURL)
      } catch {
        speakWithAppleTTS(text)
      }
    }
  }

  private func playAudioFile(at url: URL) async throws {
    let player = try AVAudioPlayer(contentsOf: url)
    player.play()
    // Wait for playback to finish
    while player.isPlaying {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
  }

  enum SpeechError: LocalizedError {
    case recognitionNotAvailable
    case microphoneNotAuthorized
    case requestCreationFailed

    var errorDescription: String? {
      switch self {
      case .recognitionNotAvailable: return "Speech recognition is not available on this device."
      case .microphoneNotAuthorized: return "Microphone permission is required for voice input."
      case .requestCreationFailed: return "Failed to create speech recognition request."
      }
    }
  }
}
